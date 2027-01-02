import AgentCore
import Foundation
import SessionCore

/// 固定任务集对照(ADR-0026 第 5 节探针第二步):思考回传开 / 关两种模式,跑同一个真实循环、同一份提示词与挂钩,
/// 只有工具和屏幕换成模拟的——不发到真桌面、不读真屏幕,所以结论只说明「多步任务里的判断与操作」,
/// 不涉及真实应用的辅助功能读得准不准。真模型与工具目录由组装根递进来(`--selftest thinking`)。
/// 两种模式之外一切相同:同一个模型、温度 0.2、同样的步数上限与挂钩;每个任务两种模式各跑 `reps` 遍,交替着跑。
public enum AgentBench {
    /// 一种模式:`carry` 为真是开了思考回传并开保留式思考,为假是今天的做法
    public struct Mode: Sendable, Equatable {
        public let carry: Bool
        public init(carry: Bool) { self.carry = carry }
        public var label: String { carry ? "开" : "关" }
    }

    /// 执行一条 run_script。第二个参数:模拟桌面的主目录,命令只该碰得到它
    public typealias Shell = @Sendable (ToolCall, URL) async -> ToolResult

    public struct Options: Sendable {
        public var modes: [Mode] = [Mode(carry: false), Mode(carry: true)]
        public var reps = 2
        /// 只跑这些任务(编号,如 W03、M05);nil = 全部
        public var only: Set<String>?
        /// 一件任务最多跑多久。步数不设上限,与真机一样;时限只防卡住一直跑
        public var limit = Duration.seconds(300)
        /// 替模拟桌面执行 run_script:第二个参数是这张桌面的主目录(临时目录)。nil = 桌面上跑不了命令
        public var shell: Shell?
        /// 主 Agent 的工具分常驻与用到才加载(ADR-0026 第 23 节),与生产一样看接口支不支持
        public var loadsToolsOnDemand = false
        /// 派活工具里列着的活的类型(与 `mainToolSpecs` 里写的一致)
        public var dispatchKinds: [String]
        /// 电脑操作干活 Agent 的工具目录(真目录:模型看到的说明与生产一样,执行落到模拟桌面)
        public let workerToolSpecs: [ToolSpec]
        /// 主 Agent 的工具目录(真目录:它自己那几个落到模拟的任务看板,执行类落到模拟桌面)
        public let mainToolSpecs: [ToolSpec]
        /// 这种模式用的模型(客户端按 `carry` 决定读不读思考、带不带回去、开不开保留式思考)
        public let model: @Sendable (Mode) -> any LanguageModel

        public init(workerToolSpecs: [ToolSpec], mainToolSpecs: [ToolSpec], dispatchKinds: [String],
                    model: @escaping @Sendable (Mode) -> any LanguageModel) {
            self.workerToolSpecs = workerToolSpecs
            self.mainToolSpecs = mainToolSpecs
            self.dispatchKinds = dispatchKinds
            self.model = model
        }
    }

    /// 一次运行的结果
    public struct Row: Sendable, Equatable, Codable {
        /// 任务编号(W = 电脑操作,M = 主 Agent)
        public let task: String
        public let title: String
        /// 模式:开 / 关
        public let mode: String
        public let rep: Int
        public let success: Bool
        /// 没达成的判据
        public let misses: [String]
        /// 执行过的工具调用数
        public let steps: Int
        public let requests: Int
        public let inputTokens: Int
        public let outputTokens: Int
        public let reasoningTokens: Int
        /// 输入里命中前缀缓存的那部分
        public let cachedTokens: Int
        public let seconds: Double
        /// 怎么收的场:done / stuck / stepLimit / truncated / error:…(主 Agent 有几轮的,保留收得最差的那一轮)
        public let ending: String
        /// 执行过的调用流水(名字 + 参数,长值截短;主 Agent 的每行前面带「第 N 轮」):查失败原因用
        public let calls: [String]
        /// 每一轮给用户的话(各截短);电脑操作任务只有一句
        public let replies: [String]
    }

    /// 一组的汇总(同一类任务、同一种模式)
    public struct Summary: Sendable, Equatable, Codable {
        public let group: String
        public let mode: String
        public let runs: Int
        public let success: Int
        public let meanSteps: Double
        public let meanRequests: Double
        public let meanInputTokens: Double
        public let meanOutputTokens: Double
        /// 其中思考多少(回传带的就是它:它大,回传才有东西可带、也才多花输入)
        public let meanReasoningTokens: Double
        public let meanSeconds: Double
    }

    /// 电脑操作任务:一句任务说明 + 对最终状态的判据。判据拿到模拟桌面的最终状态与结论,交回没达成的那些(空 = 成功)
    public struct WorkerTask: Sendable {
        public let id: String
        public let title: String
        public let instruction: String
        public let check: @Sendable (SimState, String) -> [String]
        public init(id: String, title: String, instruction: String,
                    check: @escaping @Sendable (SimState, String) -> [String]) {
            self.id = id
            self.title = title
            self.instruction = instruction
            self.check = check
        }
    }

    /// 主 Agent 任务:几轮输入(用户的话,与之后喂回去的「任务 t-N 完成:…」——真机上也是结果回来才叫醒主 Agent)+ 判据。
    /// 判据拿到每一轮的工具调用、每一轮的答复和模拟桌面的最终状态(自己动手做成的看它),交回没达成的那些
    public struct MainTask: Sendable {
        public let id: String
        public let title: String
        public let turns: [String]
        public let check: @Sendable ([[ToolCall]], [String], SimState) -> [String]
        public init(id: String, title: String, turns: [String],
                    check: @escaping @Sendable ([[ToolCall]], [String], SimState) -> [String]) {
            self.id = id
            self.title = title
            self.turns = turns
            self.check = check
        }
    }

    // MARK: - 入口

    /// `onRow`:跑完一件交一件,中途被打断也留得下前面的
    public static func run(_ options: Options, onRow: @Sendable (Row) -> Void = { _ in }) async -> [Row] {
        let only = options.only
        let workers = Self.workerTasks.filter { only?.contains($0.id) ?? true }
        let mains = Self.mainTasks.filter { only?.contains($0.id) ?? true }
        var rows: [Row] = []
        func keep(_ row: Row) {
            rows.append(row)
            onRow(row)
        }
        for rep in 1...max(options.reps, 1) {
            // 奇数遍先关后开、偶数遍先开后关:两种模式在时间上交替,别让一种总跑在前
            let modes = rep % 2 == 1 ? options.modes : options.modes.reversed()
            for task in workers {
                for mode in modes { keep(await limited(options.limit) { await runWorker(task, mode, rep, options) }) }
            }
            for task in mains {
                for mode in modes { keep(await limited(options.limit) { await runMain(task, mode, rep, options) }) }
            }
        }
        return rows
    }

    public static func summarize(_ rows: [Row]) -> [Summary] {
        let groups: [(String, (Row) -> Bool)] = [
            ("worker", { $0.task.hasPrefix("W") }), ("main", { $0.task.hasPrefix("M") }), ("all", { _ in true }),
        ]
        let modes = Array(Set(rows.map(\.mode))).sorted()
        return groups.flatMap { group, belongs in
            modes.compactMap { mode in
                let slice = rows.filter { belongs($0) && $0.mode == mode }
                guard !slice.isEmpty else { return nil }
                let n = Double(slice.count)
                func mean(_ value: (Row) -> Double) -> Double { (slice.reduce(0) { $0 + value($1) } / n * 10).rounded() / 10 }
                return Summary(group: group, mode: mode, runs: slice.count, success: slice.filter(\.success).count,
                               meanSteps: mean { Double($0.steps) }, meanRequests: mean { Double($0.requests) },
                               meanInputTokens: mean { Double($0.inputTokens) }, meanOutputTokens: mean { Double($0.outputTokens) },
                               meanReasoningTokens: mean { Double($0.reasoningTokens) }, meanSeconds: mean { $0.seconds })
            }
        }
    }

    // MARK: - 跑一件任务

    /// 到时限就取消,那件任务以 `timeout` 收场
    private static func limited(_ limit: Duration, _ work: @escaping @Sendable () async -> Row) async -> Row {
        let task = Task { await work() }
        let watchdog = Task {
            try await Task.sleep(for: limit)
            task.cancel()
        }
        defer { watchdog.cancel() }
        return await task.value
    }

    private static func ending(of error: any Error) -> String {
        Task.isCancelled ? "error:timeout" : "error:\(String(describing: type(of: error)))"
    }

    /// 两种 Agent 共用的挂钩,先后照两个运行器(WorkerAgentRunner.makeEvents):去掉记会话记录、状态块与浮窗的播报;
    /// 重试策略照挂,只是不记不显示——一次网络抖动不该把整件任务记成出错
    private static func makeEvents() -> LoopEvents {
        let events = LoopEvents()
        ModelRetryHook(policy: RetryPolicy(), on: events)
        WrapUpPrompt(on: events)
        SpinDetection(events)
        CallRule(events)
        return events
    }

    /// 这一轮怎么收的场;前面几轮已经收得更差(截断、原地打转、到墙)就留着那个,不被后面的「正常收场」盖掉
    static func ending(of outcome: LoopOutcome, after earlier: String) -> String {
        guard earlier == "done" else { return earlier }
        if outcome.truncated { return "truncated" }
        if outcome.stuck { return "stuck" }
        if outcome.hitStepLimit { return "stepLimit" }
        return "done"
    }

    static func runWorker(_ task: WorkerTask, _ mode: Mode, _ rep: Int, _ options: Options) async -> Row {
        let tap = UsageTap(options.model(mode))
        let desktop = SimDesktop(specs: options.workerToolSpecs, shell: options.shell)
        let loop = AgentLoop(model: tap, tools: desktop, sensors: desktop, system: WorkerPrompts.desktop, events: makeEvents())
        let clock = ContinuousClock()
        let started = clock.now
        var ending = "done"
        var finalText = ""
        do {
            let outcome = try await loop.run(SessionLog(id: "bench-\(task.id)-\(mode.label)-\(rep)"),
                                             opening: [OpeningInput(id: nil, text: task.instruction)])
            finalText = outcome.finalText
            ending = Self.ending(of: outcome, after: ending)
        } catch {
            ending = Self.ending(of: error)
        }
        let (state, steps) = await desktop.report()
        let misses = ending.hasPrefix("error") ? ["运行出错:\(ending)"] : task.check(state, finalText)
        return Row(task: task.id, title: task.title, mode: mode.label, rep: rep, success: misses.isEmpty, misses: misses,
                   steps: steps, requests: tap.requests, inputTokens: tap.input, outputTokens: tap.output,
                   reasoningTokens: tap.reasoning, cachedTokens: tap.cached, seconds: Self.seconds(clock.now - started), ending: ending,
                   calls: await desktop.trail(), replies: [String(finalText.prefix(160))])
    }

    @MainActor
    static func runMain(_ task: MainTask, _ mode: Mode, _ rep: Int, _ options: Options) async -> Row {
        let tap = UsageTap(options.model(mode))
        let desktop = SimDesktop(specs: options.workerToolSpecs, shell: options.shell)
        let board = SimMainTools(specs: options.mainToolSpecs, kinds: options.dispatchKinds, desktop: desktop)
        let occupancy = ScreenOccupancy()
        let clock = ContinuousClock()
        let started = clock.now
        // 一场不落盘的会话从头用到尾;对照里没有插话,每一轮的话都当作开场输入
        let sessions = AgentSessions()
        let session = try? sessions.create(kind: "bench")
        var calls: [[ToolCall]] = []
        var replies: [String] = []
        var ending = "done"
        for text in task.turns {
            let before = await board.callCount()
            // 剧本里的任务结果:没派过活就不会有,跳过(它自己做了的,喂一条假结果只会把它弄糊涂)
            if text.hasPrefix("任务 t-"), await !board.hasDispatched {
                replies.append("")
                calls.append([])
                continue
            }
            guard let session else { ending = "error:SessionCreateFailed"; break }
            // 与真机一样:屏幕按需看,每一轮从头算
            let screen = ScreenSession(holder: .init(id: AgentProfile.mainID, label: "主 Agent"), occupancy: occupancy,
                                       observation: .onDemand, context: nil)
            defer { screen.end() }
            let onDemand = options.loadsToolsOnDemand
            let catalog = OnDemandTools(inner: board, resident: MainAgentToolName.resident, isOn: { onDemand })
            let claiming = ScreenClaimingExecutor(inner: catalog, screen: screen, drivesScreen: Self.drivesSimScreen,
                                                  names: Set(board.specs.map(\.name)))
            let tools = LiveCatalog(catalog: catalog, chain: claiming)
            let loop = AgentLoop(model: tap, tools: tools, sensors: OnDemandSensor(inner: desktop, screen: screen),
                                 system: MainAgentPrompt.text + ToolLoading.catalog(of: catalog.specs),
                                 inbox: AgentInbox(session: session, handle: sessions.inboxHandle), events: makeEvents())
            do {
                let outcome = try await loop.run(session, opening: [OpeningInput(id: nil, text: text)])
                replies.append(outcome.finalText)
                calls.append(await board.calls(since: before))
                ending = Self.ending(of: outcome, after: ending)
            } catch {
                ending = Self.ending(of: error)
                calls.append([])
                replies.append("")
                break
            }
        }
        let misses = ending.hasPrefix("error") ? ["运行出错:\(ending)"] : task.check(calls, replies, await desktop.report().0)
        return Row(task: task.id, title: task.title, mode: mode.label, rep: rep, success: misses.isEmpty, misses: misses,
                   steps: calls.reduce(0) { $0 + $1.count }, requests: tap.requests, inputTokens: tap.input,
                   outputTokens: tap.output, reasoningTokens: tap.reasoning, cachedTokens: tap.cached, seconds: Self.seconds(clock.now - started),
                   ending: ending,
                   calls: calls.enumerated().flatMap { index, turn in turn.map { "第\(index + 1)轮 " + describe($0) } },
                   replies: replies.map { String($0.prefix(160)) })
    }

    /// 模拟桌面上动屏幕的那些(与 `ScreenTools` 同一个意思;模拟桌面没有会动界面的脚本)
    private static let simScreenTools: Set<String> = [
        "click", "type_text", "press_key", "scroll", "open_app", "quit_app", "run_shortcut", "look", "find_control",
    ]

    @Sendable static func drivesSimScreen(_ call: ToolCall) -> Bool { simScreenTools.contains(call.name) }

    /// 一个调用写成一行:工具名 + 参数(按参数名排序,长值截短)
    static func describe(_ call: ToolCall) -> String {
        let names: [String]
        if case .object(let fields) = call.arguments { names = fields.keys.sorted() } else { names = [] }
        let parts = names.map { key -> String in
            guard let value = call.arg(key) else { return key }
            return "\(key)=\(value.prefix(24))\(value.count > 24 ? "…" : "")"
        }
        return ([call.name] + parts).joined(separator: " ").prefix(120).description
    }

    static func seconds(_ duration: Duration) -> Double {
        let parts = duration.components
        return ((Double(parts.seconds) + Double(parts.attoseconds) / 1e18) * 10).rounded() / 10
    }
}

/// 包住真模型,数请求数与 token(用量事件是客户端发的,ADR-0026 第 3 节)
final class UsageTap: LanguageModel, @unchecked Sendable {
    private let lock = NSLock()
    private let inner: any LanguageModel
    private var seen = 0
    private var inTokens = 0
    private var outTokens = 0
    private var thoughtTokens = 0
    private var hitTokens = 0

    init(_ inner: any LanguageModel) { self.inner = inner }

    var requests: Int { lock.withLock { seen } }
    var input: Int { lock.withLock { inTokens } }
    var output: Int { lock.withLock { outTokens } }
    var reasoning: Int { lock.withLock { thoughtTokens } }
    var cached: Int { lock.withLock { hitTokens } }

    func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, Error> {
        lock.withLock { seen += 1 }
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    for try await event in self.inner.stream(request) {
                        if case .usage(let usage) = event {
                            self.lock.withLock {
                                self.inTokens += usage.input
                                self.outTokens += usage.output
                                self.thoughtTokens += usage.reasoningOutput ?? 0
                                self.hitTokens += usage.cachedInput ?? 0
                            }
                        }
                        continuation.yield(event)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
