import AgentCore
import CommonTools
import HotkeyCenter
import Permissions
import Provider
import ScreenContext
import Session
import StatusSurface
import SwiftUI
import Transcriber

@main
enum VelaMain {
    /// 自检在装配应用之前就分出去:菜单栏图标一画就会带起整套应用——接正在用的那场对话、把正式那份的插件进程当残留清掉
    static func main() {
        if CommandLine.arguments.contains("--selftest") {
            Selftest.start()
        } else {
            VelaApp.main()
        }
    }
}

struct VelaApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    init() {
        // 必须在 SwiftUI 场景装配前切 accessory,否则 MenuBarExtra 状态项不创建
        // (实测:didFinishLaunching 里切会导致零窗口、菜单栏无图标)。
        // 此刻 NSApp 全局仍为 nil,用 .shared 按需创建(隐式解包 NSApp 会崩)
        NSApplication.shared.setActivationPolicy(.accessory)
        // 数据根目录先就位(含旧数据搬迁),再碰任何读写数据的组件(ADR-0020)
        VelaHome.prepare()
        // 出厂内容写进用户目录(ADR-0064):要赶在任何读 ~/.vela 配置的组件之前
        if case .failed(let reason) = HomeSeed.run(home: VelaHome.root) {
            DebugLog.write("用户目录初始化没做完,下次启动再试:\(reason)")
            HomeSeed.startupFailure = reason
        }
    }

    var body: some Scene {
        MenuBarExtra {
            AppMenu()
                .environmentObject(AppEnvironment.shared)
        } label: {
            // 菜单栏常驻帆形 logo,不随状态变;会话状态在点开菜单后的第一行(AppMenu)
            MenuBarStatusIcon()
        }
        .menuBarExtraStyle(.menu)

        // 普通 Window 而非 Settings 场景(同 NemoNotch:Settings 场景强加偏好式工具栏、窗口不可缩放)。
        // 只从菜单「设置…」打开,启动时不弹。
        Window("Vela 设置", id: SettingsWindow.id) {
            SettingsView()
                .environmentObject(AppEnvironment.shared)
                .onAppear { SettingsWindow.bringToFront() }
                .onDisappear { SettingsWindow.didClose() }
        }
        .defaultSize(width: 688, height: 460)
        .defaultLaunchBehavior(.suppressed)
        .commands { MainMenuCommands(env: AppEnvironment.shared) }
    }
}

/// 菜单栏常驻图标:帆形 logo(模板图,系统按菜单栏明暗上色),不随会话状态变;无障碍描述仍报当前状态。
private struct MenuBarStatusIcon: View {
    @ObservedObject private var env = AppEnvironment.shared

    var body: some View {
        Image(nsImage: MenuBarSail.image)
            .accessibilityLabel(env.menuTitle)
            .registersSettingsOpener() // 图标启动就在:菜单还没点开过,对话窗口的 /settings 也打得开
    }
}

/// app 级生命周期:热键→会话路由
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var hotkeyTask: Task<Void, Never>?

    /// 启动完成之前就把通知的委托设好(ADR-0054):人点了通知上的按钮、系统把 Vela 拉起来时才接得到
    func applicationWillFinishLaunching(_ notification: Notification) {
        ReminderDelivery.install()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        routeHotkeys()
        runAgentDemoIfRequested()
        // 任务面板:上次开着就照样开。等应用启动完再建窗(场景装配阶段屏幕信息可能还没有;自检不开)
        AppEnvironment.shared.taskPanel.apply()
        // 待办面板:同样上次开着就照样开(默认关;ADR-0056 第 3 条)
        AppEnvironment.shared.todoPanel.apply()
        // 到点提醒(ADR-0054):开关开着就按当前的账排一遍系统通知;没开只把上次排着的撤掉
        Task { await AppEnvironment.shared.todoReminders.reschedule() }
        // 日程(ADR-0055):上次开着读日历,就再看一眼权限与日历表;晨报开关开着就拨闹钟,今天错过的补一次
        Task {
            let environment = AppEnvironment.shared
            await environment.calendar.restore()
            await environment.morningBrief.refresh()
        }
    }

    /// 退出前等记忆的后台写(检查点存档、任务档案)做完,最多 2 秒(ADR-0024 4.9 第 9 条:没写完的由清理前对账补)
    @MainActor
    func applicationWillTerminate(_ notification: Notification) {
        // 还在跑的脚本命令连同子进程一起终止,最多等 1 秒再强杀,没有就不等(ADR-0039)。
        // 放最前:自动重启(scripts/build-app.sh)最多等它 8 秒就 pkill,排在后面可能轮不到
        ShellScriptRunner.stopForExit()
        // 插件:先关 /events 入口,再收它们的进程(关 stdin 与 SIGTERM 一起发,1 秒不退强杀)
        AppEnvironment.shared.plugins.stopForExit()
        AppEnvironment.shared.agents.waitForMemoryWrites(timeout: .seconds(2))
        // 放掉防睡保跑的电源断言(ADR-0017 第 5 条前半句:绝不常驻)
        AppEnvironment.shared.agents.releasePowerForExit()
        // 停掉 hooks.json 的监视(自动重读)
        AppEnvironment.shared.hooks.stopWatching()
        AppEnvironment.shared.configReloader.stopWatching()
        // 断开 Webhook 连接、撤定时闹钟,最多等 1 秒
        AppEnvironment.shared.triggers.stopForExit(timeout: 1)
        // 断开全部 MCP server(本地进程收掉),最多等 2 秒(ADR-0018)
        AppEnvironment.shared.mcp.stopForExit(timeout: 2)
    }

    /// `VELA_AGENT_DEMO=1`(可配 `VELA_AGENT_TRANSCRIPT`):跳过收音直接交一句话给主 Agent,
    /// 走派活 → 干活 Agent → 工具全管道,真机 E2E 验证用(不需要麦克风)。
    /// `VELA_AGENT_POINTS="x,y;x,y"`:注入假指点(图钉,屏幕点),验证模型是否直接 `click(ref:)`(ADR-0019 P1)。
    @MainActor
    private func runAgentDemoIfRequested() {
        let environment = ProcessInfo.processInfo.environment
        guard environment["VELA_AGENT_DEMO"] == "1" else { return }
        let transcript = environment["VELA_AGENT_TRANSCRIPT"] ?? "打开微信"
        let points = Self.parsePoints(environment["VELA_AGENT_POINTS"] ?? "")
        Task {
            try? await Task.sleep(for: .seconds(1.5)) // 等面板/菜单装配稳
            let env = AppEnvironment.shared
            let snapshotter = env.snapshotter
            // 领一个新批号:有假指点才登记代号(查找落表凭它认归属;钉到下一句带指点的话或这件事做完)
            let owner = env.agents.pins.nextOwner()
            if !points.isEmpty { snapshotter.beginPointingBatch(owner) }
            do {
                let pointed = await Task.detached { // AX hit-test 是同步 IPC:不上主线程
                    points.map { point in
                        PointingInput(tool: .pin, point: point,
                                      target: snapshotter.resolvePoint(point, generation: owner))
                    }
                }.value
                for input in pointed {
                    DebugLog.write("demo 指点 \(input.point) → \(input.target.map { "[\($0.ref)] \($0.role)「\($0.label)」@\($0.appName)" } ?? "没认出")")
                }
                await env.capture.submit(transcript: transcript, pointed: pointed, pointedOwner: owner)
            }
        }
    }

    /// "x,y;x,y" → 屏幕点;格式不对的项跳过。
    static func parsePoints(_ raw: String) -> [CGPoint] {
        raw.split(separator: ";").compactMap { pair in
            let parts = pair.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
            return parts.count == 2 ? CGPoint(x: parts[0], y: parts[1]) : nil
        }
    }

    /// 热键事件 → 会话协调器。**不 await 会话本身**:事件即时处理,
    /// 执行中按键可打断(新按下 = 取消旧会话),不会排队后被陈旧回放。
    @MainActor
    private func routeHotkeys() {
        let env = AppEnvironment.shared
        hotkeyTask = Task { [weak env] in
            for await event in env?.hotkeys.events ?? AsyncStream.finished() {
                guard let coordinator = env?.coordinator else { break }
                switch event.kind {
                case .dictateDown: coordinator.press(.dictation)
                case .dictateUp: coordinator.release(.dictation)
                case .agentDown: coordinator.press(.agent)
                case .agentUp: coordinator.release(.agent)
                case .toggleHandsFree: coordinator.toggleHandsFree()
                case .dictateTap, .agentTap: env?.interruptAll() // 点按 = 停:只停主 Agent 与收音,不碰任务
                }
            }
        }
    }
}

extension AsyncStream {
    /// 空流便捷(热键缺位时路由自然结束)
    static func finished() -> AsyncStream<Element> { AsyncStream { $0.finish() } }
}
