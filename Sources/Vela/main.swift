import SwiftUI
import HotkeyCenter
import Permissions
import Transcriber
import Session
import ScreenContext

@main
struct VelaApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    init() {
        // 必须在 SwiftUI 场景装配前切 accessory,否则 MenuBarExtra 状态项不创建
        // (实测:didFinishLaunching 里切会导致零窗口、菜单栏无图标)。
        // 此刻 NSApp 全局仍为 nil,用 .shared 按需创建(隐式解包 NSApp 会崩)
        NSApplication.shared.setActivationPolicy(.accessory)
    }

    var body: some Scene {
        MenuBarExtra("Vela", systemImage: "waveform.circle.fill") {
            AppMenu()
                .environmentObject(AppEnvironment.shared)
        }
        .menuBarExtraStyle(.menu)
    }
}

/// app 级生命周期:热键→会话路由、--selftest 入口
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var hotkeyTask: Task<Void, Never>?

    func applicationDidFinishLaunching(_ notification: Notification) {
        if CommandLine.arguments.contains("--selftest") {
            runSelftest()
            return
        }
        routeHotkeys()
        runAgentDemoIfRequested()
    }

    /// `VELA_AGENT_DEMO=1`(可配 `VELA_AGENT_TRANSCRIPT`):跳过收音直接跑一遍
    /// 大脑→工具全管道,真机 E2E 验证用(不需要麦克风)。
    @MainActor
    private func runAgentDemoIfRequested() {
        guard ProcessInfo.processInfo.environment["VELA_AGENT_DEMO"] == "1" else { return }
        let transcript = ProcessInfo.processInfo.environment["VELA_AGENT_TRANSCRIPT"] ?? "打开微信"
        Task {
            try? await Task.sleep(for: .seconds(1.5))  // 等面板/菜单装配稳
            let env = AppEnvironment.shared
            env.coordinator.runAgent { await env.agent.run(transcript: transcript) }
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
                }
            }
        }
    }

    /// `--selftest m1`:不进 UI 的模块自检汇总,跑完退出
    @MainActor
    private func runSelftest() {
        Task {
            let env = AppEnvironment.shared
            print("== Vela M1 selftest ==")

            // 权限快照
            let reports = await env.permissions.snapshot()
            for r in reports { print("perm \(r.item.rawValue): \(String(describing: r.state))") }

            // 转写管道自检(合成 PCM,不占麦克风;需语音识别权限)
            await ASRSelftest.run()

            // 注入:干跑捕获(不注入文字,仅报告目标判定)
            env.injector.captureTarget()

            // 屏幕观察:前台窗口 AX 快照(大脑每轮看到的就是这段)
            let started = ContinuousClock.now
            let snapshot = await Task.detached { AXSnapshotter().capture() }.value
            print("snapshot: \(snapshot.elements.count) 元素 / \(snapshot.texts.count) 段文字,耗时 \(ContinuousClock.now - started)")
            print(ScreenSensor.render(snapshot).split(separator: "\n").prefix(25).joined(separator: "\n"))

            if let err = env.startupError { print("startupError: \(err)") }
            print("== selftest 完成 ==")
            NSApp.terminate(nil)
        }
    }
}

extension AsyncStream {
    /// 空流便捷(热键缺位时路由自然结束)
    static func finished() -> AsyncStream<Element> { AsyncStream { $0.finish() } }
}
