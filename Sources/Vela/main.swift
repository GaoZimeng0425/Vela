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
struct VelaApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    init() {
        // 必须在 SwiftUI 场景装配前切 accessory,否则 MenuBarExtra 状态项不创建
        // (实测:didFinishLaunching 里切会导致零窗口、菜单栏无图标)。
        // 此刻 NSApp 全局仍为 nil,用 .shared 按需创建(隐式解包 NSApp 会崩)
        NSApplication.shared.setActivationPolicy(.accessory)
        // 数据根目录先就位(含旧数据搬迁),再碰任何读写数据的组件——selftest 入口同样依赖(ADR-0020)
        VelaHome.prepare()
        // 出厂内容写进用户目录(ADR-0064):要赶在任何读 ~/.vela 配置的组件之前
        if case .failed(let reason) = HomeSeed.run(home: VelaHome.root) {
            DebugLog.write("用户目录初始化没做完,下次启动再试:\(reason)")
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

/// app 级生命周期:热键→会话路由、--selftest 入口
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var hotkeyTask: Task<Void, Never>?

    /// 启动完成之前就把通知的委托设好(ADR-0054):人点了通知上的按钮、系统把 Vela 拉起来时才接得到
    func applicationWillFinishLaunching(_ notification: Notification) {
        guard !CommandLine.arguments.contains("--selftest") else { return }
        ReminderDelivery.install()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if CommandLine.arguments.contains("--selftest") {
            let args = CommandLine.arguments
            if args.contains("llm") {
                runLLMSelftest()
            } else if args.contains("asr-baseline") {
                runASRBaseline(dir: Self.optionValue(after: "asr-baseline", in: args))
            } else if args.contains("asr-smoke") {
                runASRSmoke(dir: Self.optionValue(after: "asr-smoke", in: args))
            } else if args.contains("thinking") {
                runThinkingSelftest(scope: Self.optionValue(after: "thinking", in: args))
            } else {
                runSelftest()
            }
            return
        }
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
        guard !CommandLine.arguments.contains("--selftest") else { return }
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

    /// --selftest 的子命令词表(optionValue 据此不把另一个子命令误当目录值)。
    static let selftestKeywords: Set<String> = ["llm", "asr-baseline", "asr-smoke", "thinking"]

    /// 子命令后跟的位置参数(目录等);不以 `-` 开头且不是另一个子命令才算值。
    static func optionValue(after keyword: String, in args: [String]) -> String? {
        guard let index = args.firstIndex(of: keyword), index + 1 < args.count else { return nil }
        let next = args[index + 1]
        return next.hasPrefix("-") || selftestKeywords.contains(next) ? nil : next
    }

    /// `--selftest asr-baseline [目录]`:语料逐条跑分(工单 04)。
    @MainActor
    fileprivate func runASRBaseline(dir: String?) {
        Task {
            await ASRBaselineRunner.run(dir: dir.map { URL(fileURLWithPath: $0) })
            NSApp.terminate(nil)
        }
    }

    /// `--selftest asr-smoke [目录]`:一键生成 say 合成冒烟语料(工单 04)。
    @MainActor
    fileprivate func runASRSmoke(dir: String?) {
        Task {
            await ASRSmokeCorpus.generate(dir: dir.map { URL(fileURLWithPath: $0) })
            NSApp.terminate(nil)
        }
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
            let snapshot = await Task.detached { await AXSnapshotter().capture() }.value
            print("snapshot: \(snapshot.elements.count) 元素 / \(snapshot.texts.count) 段文字,耗时 \(ContinuousClock.now - started)")
            print(ScreenSensor.render(snapshot).split(separator: "\n").prefix(25).joined(separator: "\n"))

            print("== selftest 完成 ==")
            NSApp.terminate(nil)
        }
    }
}

// MARK: - `--selftest llm`:真端点冒烟(只发合成数据:不读屏、不执行任何动作)

extension AppDelegate {
    @MainActor
    fileprivate func runLLMSelftest() {
        Task {
            print("== Vela LLM selftest(合成数据)==")
            let resolved = ModelKeyResolver.live().resolve(.default)
            resolved.problem.map { print("llm: \($0)") }
            guard let key = resolved.key else {
                print("llm: 智谱地址没有可用的 key(设置的「模型」页或 ZAI_API_KEY)")
                NSApp.terminate(nil)
                return
            }
            var rows = await LLMBenchmark.run(
                candidates: ["glm-5.3", "glm-5.3-flash", "glm-5.3-flashx", "glm-5-turbo"],
                effort: "low", reps: 3, tools: ToolRegistry().specs, key: key)
            rows.sort { (Double($0.correct) / Double(max($0.total, 1)), $0.medianMs ?? .infinity)
                < (Double($1.correct) / Double(max($1.total, 1)), $1.medianMs ?? .infinity)
            }
            print("== 决策模型基准(正确率优先,延迟看中位;判据见工单 10)==")
            for row in rows {
                let median = row.medianMs.map { String(format: "%.0fms", $0) } ?? "n/a"
                let detail = LLMBenchmark.scenarios
                    .map { "\($0.id)=\(row.perScenario[$0.id] ?? 0)/3" }.joined(separator: " ")
                print("llm-bench \(row.candidate): \(row.correct)/\(row.total) 正确 | 中位 \(median) | 失败 \(row.failures) | \(detail)")
            }
            // 用量与结束原因的形状(ADR-0026 第 3 节):文本模型带着工具目录发一次
            await Self.probeBrain(key: key, effort: "low")
            await Self.probeVision(key: key)
            print("== LLM selftest 完成 ==")
            NSApp.terminate(nil)
        }
    }
}

// MARK: - `--selftest thinking [pilot]`:思考回传开 / 关的固定任务集对照(ADR-0026 第 5 节探针第二步)

extension AppDelegate {
    /// 真模型、模拟桌面与模拟看板:不发到真桌面。不带参数是全量(20 条任务,两种模式各两遍);
    /// `pilot` 是试跑(电脑操作、主 Agent 各两条,各跑一遍),先看形状与花费再跑全量;
    /// 也可以直接给任务编号(逗号隔开,如 W06,M03;每种模式跑一遍),改了模拟桌面之后单验几条。
    /// 思考强度不读这台机器的设置,默认取出厂档;换档用环境变量 VELA_BENCH_EFFORT(low / high / max),开跑前打进设置行。
    /// 先打一行 `thinking-bench-setup {JSON}`,每次运行打一行 `thinking-bench {JSON}`,汇总打 `thinking-bench-summary {JSON}`
    /// (键按字母序;中文转成 \u 转义,机器好读)
    @MainActor
    fileprivate func runThinkingSelftest(scope: String?) {
        Task {
            print("== Vela thinking selftest(思考回传开 / 关对照;模拟桌面,只发合成数据)==")
            // 决策模型照设置页选的那个(地址、key、名字、输出上限)
            let launched = ModelConfigStore(defaults: .standard).loadAtLaunch(hasDefaultKey: true)
            let plan = ModelPlan(config: launched.config, keys: .live())
            ([launched.problem].compactMap { $0 } + plan.problems).forEach { print("thinking: \($0)") }
            guard let brain = plan.brain else {
                print("thinking: 设置里没有配好的决策模型")
                NSApp.terminate(nil)
                return
            }
            // 思考强度不读这台机器的设置(量出来的东西要能照着复现):默认取出厂档,换档用环境变量
            if let wanted = ProcessInfo.processInfo.environment["VELA_BENCH_EFFORT"], !ModelPreferences.effortLevels.contains(wanted) {
                print("thinking: VELA_BENCH_EFFORT 不认识「\(wanted)」,按出厂档跑")
            }
            let effort = ProcessInfo.processInfo.environment["VELA_BENCH_EFFORT"]
                .flatMap { ModelPreferences.effortLevels.contains($0) ? $0 : nil } ?? ModelPreferences.defaultEffort
            let kinds: [(id: String, summary: String)] = [("desktop", "操作电脑:打开应用、点击、输入、整理文件"),
                                                          ("rewrite", "改写选中文字")]
            // 与真机的目录一样带上 look、read_image、find_control:执行落到模拟桌面,这里给的依赖不会被用到
            let workerSpecs = ToolRegistry(vision: UnconfiguredModel(), screenshot: { nil },
                                           finder: { _ in ControlSearch(elements: [], truncated: false) }).specs
            var options = AgentBench.Options(workerToolSpecs: workerSpecs, mainToolSpecs: MainAgentTools.specs(kinds: kinds) + workerSpecs,
                                             dispatchKinds: kinds.map(\.id)) { mode in
                // 照组装根给主模型的配置;两种模式只差回传与保留式思考这两项
                var config = OpenAICompatibleClient.Config(apiKey: brain.key, baseURL: brain.endpoint.requestURL)
                config.model = brain.model
                config.reasoningEffort = effort
                config.maxTokens = brain.maxOutputTokens
                config.carryReasoning = mode.carry
                config.clearThinking = mode.carry
                return OpenAICompatibleClient(config: config)
            }
            if scope == "pilot" {
                options.reps = 1
                options.only = ["W01", "W06", "M01", "M02"]
            } else if let scope {
                options.reps = 1
                options.only = Set(scope.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) })
            }
            let every = Set(AgentBench.workerTasks.map(\.id) + AgentBench.mainTasks.map(\.id))
            if let unknown = options.only?.subtracting(every), !unknown.isEmpty {
                print("thinking: 这些编号不在任务集里,不跑:\(unknown.sorted().joined(separator: "、"))")
            }
            let picked = every.filter { options.only?.contains($0) ?? true }.count
            guard picked > 0 else {
                print("thinking: 没有匹配的任务编号:\(scope ?? "")")
                NSApp.terminate(nil)
                return
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            func line(_ value: some Encodable) -> String {
                (try? encoder.encode(value)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
            }
            struct Setup: Encodable { let model: String; let effort: String; let reps: Int; let tasks: Int }
            print("thinking-bench-setup " + line(Setup(model: brain.model, effort: effort,
                                                       reps: options.reps, tasks: picked)))
            let rows = await AgentBench.run(options)
            for row in rows { print("thinking-bench " + line(row)) }
            for summary in AgentBench.summarize(rows) { print("thinking-bench-summary " + line(summary)) }
            print("== thinking selftest 完成 ==")
            NSApp.terminate(nil)
        }
    }

    /// 文本模型 + 工具目录:验证流式文本增量与 tool_stream 分片拼接。
    private static func probeBrain(key: String, effort: String?) async {
        var config = OpenAICompatibleClient.Config(apiKey: key)
        config.reasoningEffort = effort
        let brain = OpenAICompatibleClient(config: config)
        let request = ModelRequest(
            system: "你是 macOS 语音助手的大脑,通过调用工具完成任务。每轮只调用一个工具。",
            items: [
                .user("用户说:「在搜索框里输入 hello」"),
                .observation(Observation(text: "【屏幕观察】应用:Safari\n可操作元素:\n[e1] textfield「搜索」 @(400,60)\n[e2] button「前往」 @(700,60)")),
            ],
            tools: ToolRegistry().specs)
        let started = ContinuousClock.now
        var firstDelta: Duration?
        do {
            for try await event in brain.stream(request) {
                switch event {
                case .textDelta:
                    if firstDelta == nil { firstDelta = ContinuousClock.now - started }
                // 用量与结束原因照实打印:拿它对接口回报的字段形状(ADR-0026 第 3 节)
                case .usage(let usage):
                    print("brain: usage 输入=\(usage.input) 输出=\(usage.output) 合计=\(usage.total) "
                        + "缓存输入=\(usage.cachedInput.map(String.init) ?? "没报") 思考输出=\(usage.reasoningOutput.map(String.init) ?? "没报")")
                case .finished(let reason):
                    print("brain: finish=\(reason)")
                case .done(let message):
                    print("brain(effort=\(effort ?? "默认")): 总耗时 \(ContinuousClock.now - started),首字 \(firstDelta.map { "\($0)" } ?? "无文本")")
                    print("brain: text=「\(message.text)」")
                    for call in message.calls { print("brain: call \(call.name) id=\(call.id) args=\(call.arguments.encoded())") }
                }
            }
        } catch {
            print("brain: 失败 \(error)")
        }
    }

    /// 视觉模型(look 通道):白底 800×600,红方块中心 (300,200),问坐标。
    private static func probeVision(key: String) async {
        var config = OpenAICompatibleClient.Config(apiKey: key)
        config.model = "glm-5.3-flash"
        let look = LookTool(vision: OpenAICompatibleClient(config: config), screenshot: { Self.syntheticJPEG() })
        let started = ContinuousClock.now
        let result = await look.execute(ToolCall(name: "look", args: ["question": "红色方块的中心坐标是多少?"]))
        print("vision: 耗时 \(ContinuousClock.now - started) 期望≈(300,200) → \(result)")
    }

    private static func syntheticJPEG() -> Data? {
        let width = 800, height = 600
        guard let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.setFillColor(CGColor(red: 0.9, green: 0.1, blue: 0.1, alpha: 1))
        // CG 原点在左下:顶部坐标 y=200 → 底部坐标 600-200
        ctx.fill(CGRect(x: 300 - 40, y: Double(height) - 200 - 40, width: 80, height: 80))
        guard let image = ctx.makeImage() else { return nil }
        return NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [.compressionFactor: 0.8])
    }
}

extension AsyncStream {
    /// 空流便捷(热键缺位时路由自然结束)
    static func finished() -> AsyncStream<Element> { AsyncStream { $0.finish() } }
}
