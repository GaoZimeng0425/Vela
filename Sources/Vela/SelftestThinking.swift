import AgentCore
import AppKit
import CommonTools
import Provider
import ScreenContext
import Session

// MARK: - `--selftest thinking [pilot]`:思考回传开 / 关的固定任务集对照(ADR-0026 第 5 节探针第二步)

extension Selftest {
    /// 真模型、模拟桌面与模拟看板:不发到真桌面。不带参数是全量(22 条任务,两种模式各两遍);
    /// `pilot` 是试跑(电脑操作、主 Agent 各两条,各跑一遍),先看形状与花费再跑全量;
    /// 也可以直接给任务编号(逗号隔开,如 W06,M03;每种模式跑一遍),改了模拟桌面之后单验几条。
    /// 思考强度不读这台机器的设置,默认取出厂档;换档用环境变量 VELA_BENCH_EFFORT(low / high / max),开跑前打进设置行。
    /// 先打一行 `thinking-bench-setup {JSON}`,每次运行打一行 `thinking-bench {JSON}`,汇总打 `thinking-bench-summary {JSON}`
    /// (键按字母序;中文转成 \u 转义,机器好读)
    @MainActor
    static func runThinking(scope: String?) {
        Task {
            print("== Vela thinking selftest(思考回传开 / 关对照;模拟桌面,只发合成数据)==")
            // 决策模型照设置页选的那个(地址、key、名字、输出上限)
            // 只读:搬旧设置、刷新参数后存回去都是正式启动的事
            guard case .loaded(let saved) = ModelConfigStore(defaults: .standard).load() else {
                print("thinking: 读不到模型设置")
                NSApp.terminate(nil)
                return
            }
            let plan = ModelPlan(config: saved.refreshingFallbackLimits(), keys: .live())
            plan.problems.forEach { print("thinking: \($0)") }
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
            let kinds: [(id: String, summary: String)] = [("desktop", "操作电脑:打开应用、点击、输入、整理文件")]
            // 与真机的目录一样带上 look、read_image、find_control:执行落到模拟桌面,这里给的依赖不会被用到
            let workerSpecs = ToolRegistry(vision: UnconfiguredModel(), screenshot: { nil },
                                           finder: { _ in ControlSearch(elements: [], truncated: false) }).specs
            let mainSpecs = MainAgentTools.specs(kinds: kinds) + TodoTools.all + ScheduleTools.all + workerSpecs
            var options = AgentBench.Options(workerToolSpecs: workerSpecs, mainToolSpecs: mainSpecs,
                                             dispatchKinds: kinds.map(\.id)) { mode in
                // 照组装根给主模型的配置;两种模式只差回传与保留式思考这两项
                var config = OpenAICompatibleClient.Config(apiKey: brain.key, baseURL: brain.messagesURL ?? brain.endpoint.requestURL)
                if brain.messagesURL != nil { config.wire = .messages }
                config.model = brain.model
                config.reasoningEffort = effort
                config.maxTokens = brain.maxOutputTokens
                config.carryReasoning = mode.carry
                config.clearThinking = mode.carry
                return OpenAICompatibleClient(config: config)
            }
            options.loadsToolsOnDemand = brain.messagesURL != nil
            options.shell = { call, home in await RunScriptTool(runner: BenchScriptRunner(home: home)).execute(call) }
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
            @Sendable func line(_ value: some Encodable) -> String {
                (try? encoder.encode(value)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
            }
            struct Setup: Encodable { let model: String; let effort: String; let reps: Int; let tasks: Int }
            print("thinking-bench-setup " + line(Setup(model: brain.model, effort: effort,
                                                       reps: options.reps, tasks: picked)))
            let rows = await AgentBench.run(options) { row in
                print("thinking-bench " + line(row))
                fflush(stdout) // 输出接到文件时不攒着:中途被打断也留得下前面的
            }
            for summary in AgentBench.summarize(rows) { print("thinking-bench-summary " + line(summary)) }
            print("== thinking selftest 完成 ==")
            NSApp.terminate(nil)
        }
    }
}
