import Foundation
import Testing
import SessionCore
@testable import AgentCore

/// 循环只重排、行为不变的验收:改循环之前先用旧代码跑一遍这组固定剧本,把每一步发出的请求、账上的每一条、播报的先后
/// 录成样本(`Fixtures/LoopGolden/`);之后每跑一遍都与样本逐字对照。
/// 样本是循环还记旧账的时候录下的;循环改成往会话日志追加事件(ADR-0033 第 11.3 节)之后**没有重录**——
/// 每跑一遍,结局、每一步发出的请求、播报的先后照旧与样本逐字对照;样本里账上的条目再按旧账的模型投影折一遍,
/// 与新循环给模型的历史逐条对照(ADR-0033 第 11.7 节「新旧各跑一遍」),入账的先后也逐条对照。
/// 以后样本过期要重录时设 `VELA_RECORD_LOOP_GOLDEN=1` 跑一次——重录等于换了基准,提交说明里要写明为什么行为该变。
/// 重录的样本里没有旧账的条目(`entry` 行),换成给模型的历史(`view` 行)。
@Suite("循环:改前改后的对照样本", .timeLimit(.minutes(1)))
struct LoopGoldenTests {

    // AgentCore 与 SessionCore 都有 `AssistantMessage`、`TokenUsage`:这里说的是 provider 层那一对(AgentCore 的)
    typealias AssistantMessage = AgentCore.AssistantMessage
    typealias TokenUsage = AgentCore.TokenUsage
    /// 替身用的错。留在这个套件里:对照样本记的是它出错时的原话,带着完整的类型名,挪了位置样本就对不上
    struct Boom: Error {}

    // MARK: - 样本文件

    private static let directory = URL(fileURLWithPath: #filePath)  // Tests/AgentCoreTests/本文件
        .deletingLastPathComponent().appendingPathComponent("Fixtures/LoopGolden")
    private static let recording = ProcessInfo.processInfo.environment["VELA_RECORD_LOOP_GOLDEN"] == "1"

    private func golden(_ name: String, _ build: (inout Rig) -> Void) async throws {
        var rig = Rig(model: ScriptedLoopModel([]))
        build(&rig)
        let (actual, session) = try await Self.lines(rig)
        let url = Self.directory.appendingPathComponent("\(name).txt")
        if Self.recording {
            try FileManager.default.createDirectory(at: Self.directory, withIntermediateDirectories: true)
            try (actual.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
            return
        }
        let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        let recorded = text.split(separator: "\n", omittingEmptySubsequences: false).dropLast().map(String.init)
        let baseline = Baseline(recorded)
        #expect(actual == baseline.expected, "\(name):与样本对不上")
        // 旧样本里入账的先后:每一条追加或替换的条目 ↔ 新日志里按先后排的消息事件
        #expect(session.loggedItems == baseline.loggedItems, "\(name):入账的先后与样本对不上")
    }

    // MARK: - 跑一遍,录成行

    /// 一场剧本的配置
    private struct Rig {
        var model: any LanguageModel
        var tools: any ToolExecuting = ScriptedTools(specs: [])
        var sensors: (any Sensing)?
        var system = "sys"
        var maxSteps = 30
        /// 这些工具声明「不用先看最新屏幕」:几个可以排在同一步、挨个执行(ADR-0026 第 7 节)。其余按默认,
        /// 一步只做第一个会改屏幕的动作
        var calm: Set<String> = []
        var context: (any RuntimeContextProviding)?
        var memoryCatalog: (any RuntimeContextProviding)?
        /// 第 k 次请求时往插队格放的话(按先后)
        var steersAt: [Int: [(id: String, text: String)]] = [:]
        var compactor: any Compacting = NoCompaction()
        var modelName: String? = "glm"
        var opening = [OpeningInput(id: nil, text: "任务")]
    }

    /// 旧样本:`entry` 行是旧账的条目,按旧账的模型投影折出给模型的历史;其余行照录的比
    private struct Baseline {
        /// 期望新循环录出的行
        let expected: [String]
        /// 旧账上入账过的条目(含后来被替换盖掉的),按先后;新录的样本没有这一项
        let loggedItems: [ConversationItem]?

        init(_ recorded: [String]) {
            var expected: [String] = []
            var entries: [LedgerEntry] = []
            for line in recorded {
                if line.hasPrefix("entry\t") {
                    if let entry = LoopGoldenTests.decode(LedgerEntry.self, line.dropFirst("entry\t".count)) { entries.append(entry) }
                    continue
                }
                if LoopGoldenTests.retiredBroadcasts.contains(where: { line.hasPrefix("event\t\($0)\t") }) { continue }
                expected.append(line)
            }
            if entries.isEmpty {
                // 新录的样本:给模型的历史直接记在 `view` 行里
                loggedItems = nil
            } else {
                let view: [ConversationItem] = (try? Conversation(entries: entries))?.compactedForModel() ?? []
                expected.insert(contentsOf: view.map { "view\t" + LoopGoldenTests.json($0) }, at: 1)
                loggedItems = entries.compactMap { entry in
                    if case .item(let item, _) = entry.kind { return item }
                    return nil
                }
            }
            self.expected = expected
        }
    }

    /// 四种已退役的播报(ADR-0033 第 11.3 节):样本里有、新循环不再发
    private static let retiredBroadcasts = ["appended", "inputRead", "requestAppended", "compactionAppended"]

    private static func decode<T: Decodable>(_ type: T.Type, _ text: Substring) -> T? {
        try? JSONDecoder().decode(T.self, from: Data(text.utf8))
    }

    /// 把记下的播报写成行
    private static func describe(_ event: Broadcast) -> String {
        switch event {
        case .thinking(let step): "event\tthinking\t\(step)"
        case .textDelta(let text): "event\ttextDelta\t\(json(text))"
        case .executing(let step, let call): "event\texecuting\t\(step)\t\(json(call))"
        case .toolFinished(let call, let result): "event\ttoolFinished\t\(json(call))\t\(json(result))"
        }
    }

    private static func json(_ value: some Encodable) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: (try? encoder.encode(value)) ?? Data("编码失败".utf8), as: UTF8.self)
    }

    private struct RequestDump: Encodable {
        let system: String
        let items: [ConversationItem]
        let tools: [ToolSpec]
        let runtimeContext: String?
        init(_ request: ModelRequest) {
            system = request.system
            items = request.items
            tools = request.tools
            runtimeContext = request.runtimeContext
        }
    }

    private struct OutcomeDump: Encodable {
        let finalText: String
        let lastToolOK: Bool
        let hitStepLimit: Bool
        let stuck: Bool
        /// 下面三项只在不是默认值时写(ADR-0026 4.2、第 8 节):没变的行为,样本逐字不变
        let truncated: Bool?
        let droppedCalls: Int?
        let stuckReason: String?
        init(_ outcome: LoopOutcome) {
            finalText = outcome.finalText
            lastToolOK = outcome.lastToolOK
            hitStepLimit = outcome.hitStepLimit
            stuck = outcome.stuck
            truncated = outcome.truncated ? true : nil
            droppedCalls = outcome.droppedCalls > 0 ? outcome.droppedCalls : nil
            stuckReason = outcome.stuckReason?.rawValue
        }
    }

    private struct AbortDump: Encodable {
        let reason: String
        let underlying: String
        init(_ aborted: LoopAborted) {
            reason = aborted.reason
            underlying = String(describing: type(of: aborted.underlying))
        }
    }

    /// 跑一遍剧本,录成行;交回这场会话(核对入账的先后用)
    private static func lines(_ rig: Rig) async throws -> ([String], SessionLog) {
        // 照生产里的接法组装:请求尾部的两个挂钩、空转识别、一步多调用的规则(内置挂钩),再挂记播报的
        let events = LoopEvents().tail(rig.context, catalog: rig.memoryCatalog)
        SpinDetection(events)
        CallRule(events)
        let tape = Broadcast.recording(on: events)
        var tools = rig.tools
        if !rig.calm.isEmpty, let scripted = tools as? ScriptedTools {
            tools = ScriptedTools(specs: scripted.specs.map(\.name), behavior: scripted.behavior, calm: rig.calm)
        }
        let world = try makeWorld()
        if let model = rig.model as? ScriptedLoopModel {
            model.onStep = { step in
                for message in rig.steersAt[step] ?? [] { try? world.inbox.steer(message.text, id: message.id) }
            }
        }
        var out: [String] = []
        let loop = AgentLoop(model: rig.model, tools: tools, sensors: rig.sensors, system: rig.system, maxSteps: rig.maxSteps,
                             inbox: rig.steersAt.isEmpty ? nil : world.inbox, compactor: rig.compactor, modelName: rig.modelName,
                             events: events)
        do {
            let outcome = try await loop.run(world.session, opening: rig.opening)
            out.append("outcome\t" + json(OutcomeDump(outcome)))
        } catch let aborted as LoopAborted {
            out.append("abort\t" + json(AbortDump(aborted)))
        } catch {
            out.append("unexpected\t\(error)")
        }
        out += world.session.modelItems.map { "view\t" + json($0) }
        out += (rig.model as? ScriptedLoopModel)?.requests.enumerated().map { "request\t\($0.offset)\t" + json(RequestDump($0.element)) } ?? []
        out += tape.all.map(Self.describe)
        out += (rig.compactor as? ScriptedCompactor)?.log ?? []
        return (out, world.session)
    }

    // MARK: - 剧本

    private static let screenTools = ["look", "click", "type_text"]

    @Test("纯对话:一轮收口")
    func talk() async throws {
        try await golden("talk") { $0.model = ScriptedLoopModel([.say("十月十九")]) }
    }

    @Test("多步:每步重采观察,状态块与记忆目录每步现画,工具结果按调用 id 回喂")
    func multiStep() async throws {
        try await golden("multiStep") { rig in
            rig.model = ScriptedLoopModel([.call("c1", "look", text: "先看", deltas: ["先", "看"]), .call("c2", "click"), .say("都办好了", deltas: ["好"])])
            rig.tools = ScriptedTools(specs: Self.screenTools)
            rig.sensors = ScriptedScreen()
            rig.context = ScriptedTail(["状态一", "状态二", "状态三"])
            rig.memoryCatalog = ScriptedTail(["目录一", "目录二"])
        }
    }

    @Test("插队:执行中到的插话下一个步边界读到;模型收口时格里有话就再走一步")
    func steer() async throws {
        try await golden("steer") { rig in
            rig.model = ScriptedLoopModel([.call("c1", "click"), .call("c2", "look"), .say("先回"), .say("再回")])
            rig.tools = ScriptedTools(specs: Self.screenTools)
            rig.steersAt = [2: [(id: "s1", text: "插一句"), (id: "s2", text: "再插一句")], 3: [(id: "s3", text: "第三句")]]
        }
    }

    @Test("上下文超长:强制压缩后重发,重发带同一份尾部")
    func overflow() async throws {
        try await golden("overflow") { rig in
            rig.model = ScriptedLoopModel([.call("c1", "look"), .overflow, .say("完成")])
            rig.tools = ScriptedTools(specs: Self.screenTools)
            rig.sensors = ScriptedScreen()
            rig.context = ScriptedTail(["状态"])
            rig.memoryCatalog = ScriptedTail(["目录"])
            rig.compactor = ScriptedCompactor(slimOnOverflow: true)
        }
    }

    @Test("步边界瘦身:替换条目入账,之后重记一条请求配置")
    func slimAtBoundary() async throws {
        try await golden("slimAtBoundary") { rig in
            rig.model = ScriptedLoopModel([.call("c1", "look"), .call("c2", "click"), .say("好")])
            rig.tools = ScriptedTools(specs: Self.screenTools)
            rig.sensors = ScriptedScreen()
            rig.compactor = ScriptedCompactor(slimAt: [2])
        }
    }

    @Test("连着被拦:第 3 步之后原地打转收口")
    func stuck() async throws {
        try await golden("stuck") { rig in
            rig.model = ScriptedLoopModel([.call("c1", "click"), .call("c2", "click"), .call("c3", "click"), .call("c4", "click"), .say("收口")])
            rig.tools = ScriptedTools(specs: Self.screenTools, behavior: ["click": .refused("未执行:前台守卫拦下")])
        }
    }

    @Test("读进插话后重数:第 5 步收口")
    func stuckAfterSteer() async throws {
        try await golden("stuckAfterSteer") { rig in
            rig.model = ScriptedLoopModel((1...6).map { .call("c\($0)", "click") } + [.say("收口")])
            rig.tools = ScriptedTools(specs: Self.screenTools, behavior: ["click": .refused("未执行:前台守卫拦下")])
            rig.steersAt = [2: [(id: "s", text: "换个做法")]]
        }
    }

    @Test("一步只做一个会改屏幕的动作:第二个调用回未执行")
    func batchLimit() async throws {
        try await golden("batchLimit") { rig in
            rig.model = ScriptedLoopModel([.calls([("a", "click"), ("b", "type_text")]), .say("好")])
            rig.tools = ScriptedTools(specs: Self.screenTools)
        }
    }

    @Test("不用看最新屏幕的调用:几个排在同一步,挨个执行")
    func calmCallsRunInTurn() async throws {
        try await golden("calmCallsRunInTurn") { rig in
            rig.model = ScriptedLoopModel([.calls([("a", "click"), ("b", "click")], text: "做两件"), .say("好")])
            rig.tools = ScriptedTools(specs: Self.screenTools)
            rig.calm = Set(Self.screenTools)
        }
    }

    // 同时跑的那一批不进对照样本:几个调用谁先执行完由调度定,播报的先后不固定(`LoopBatchTests` 用能排先后顺序的替身测)

    @Test("输出被截断:回复入账,调用全部不留,这一轮按「输出被截断」收尾")
    func truncated() async throws {
        try await golden("truncated") { rig in
            let call = ToolCall(id: "a", name: "click", args: [:])
            rig.model = ScriptedLoopModel([.truncated(AssistantMessage(text: "先看一眼", calls: [call]), deltas: ["先", "看"])])
            rig.tools = ScriptedTools(specs: Self.screenTools)
        }
    }

    @Test("接口回报了用量:随回复入账")
    func usageOnLedger() async throws {
        try await golden("usageOnLedger") { rig in
            var beat = ScriptedBeat.call("c1", "look")
            beat.usage = TokenUsage(input: 2_400, output: 80, cachedInput: 2_100)
            rig.model = ScriptedLoopModel([beat, .say("好")])
            rig.tools = ScriptedTools(specs: Self.screenTools)
        }
    }

    @Test("同参数重复:执行到第 3 次,第 4 次起拦下;再连着 3 步没执行,按原地打转收口,原因是同参数重复")
    func repeatedCall() async throws {
        try await golden("repeatedCall") { rig in
            rig.model = ScriptedLoopModel(Array(repeating: .call("c", "click"), count: 8) + [.say("收口")])
            rig.tools = ScriptedTools(specs: Self.screenTools)
        }
    }

    @Test("同一个工具连着失败 3 次:按原地打转收口,原因是连续失败")
    func repeatedFailure() async throws {
        try await golden("repeatedFailure") { rig in
            rig.model = ScriptedLoopModel((1...8).map { .call("c\($0)", "click") } + [.say("收口")])
            rig.tools = ScriptedTools(specs: Self.screenTools, behavior: ["click": .failed("没干成")])
        }
    }

    @Test("同一步里调用 id 重复:改写成「原 id_序号」")
    func duplicateIDs() async throws {
        try await golden("duplicateIDs") { rig in
            rig.model = ScriptedLoopModel([.call("x", "click"), .call("x", "look"), .say("好")])
            rig.tools = ScriptedTools(specs: Self.screenTools)
        }
    }

    @Test("模型出错:按模型出错收尾,带回已入账的部分")
    func modelError() async throws {
        try await golden("modelError") { rig in
            rig.model = ScriptedLoopModel([.say("先说"), .modelFails])
            rig.sensors = ScriptedScreen()
        }
    }

    @Test("工具抛错:这个调用与同批余下都配对,按工具出错收尾")
    func toolError() async throws {
        try await golden("toolError") { rig in
            rig.model = ScriptedLoopModel([.calls([("a", "click"), ("b", "click")])])
            rig.tools = ScriptedTools(specs: Self.screenTools, behavior: ["click": .throwsOther])
            rig.calm = Set(Self.screenTools)
        }
    }

    @Test("放行被拒:被拒的调用与同批余下都有配对结果")
    func gateDenied() async throws {
        try await golden("gateDenied") { rig in
            rig.model = ScriptedLoopModel([.calls([("a", "click"), ("b", "click")])])
            rig.tools = ScriptedTools(specs: Self.screenTools, behavior: ["click": .gateDenied("终端里的回车需要放行")])
            rig.calm = Set(Self.screenTools)
        }
    }

    @Test("执行中被停止:真实结果入账后按打断收尾")
    func cancelledDuringTool() async throws {
        try await golden("cancelledDuringTool") { rig in
            rig.model = ScriptedLoopModel([.calls([("a", "click"), ("b", "click")])])
            rig.tools = ScriptedTools(specs: Self.screenTools, behavior: ["click": .cancelled("已被打断")])
            rig.calm = Set(Self.screenTools)
        }
    }

    @Test("步数用尽:执行满 maxSteps 步后强制收口")
    func stepLimit() async throws {
        try await golden("stepLimit") { rig in
            rig.model = ScriptedLoopModel([.call("c", "click", text: "再来")])
            rig.tools = ScriptedTools(specs: Self.screenTools)
            rig.maxSteps = 3
        }
    }

    @Test("同批里一个失败不拦其余的:前一个失败了,后一个照常执行")
    func failureDoesNotBlock() async throws {
        try await golden("failureDoesNotBlock") { rig in
            rig.model = ScriptedLoopModel([.calls([("a", "click"), ("b", "look")], text: "做两件"), .say("好")])
            rig.tools = ScriptedTools(specs: Self.screenTools, behavior: ["click": .failed("没干成")])
            rig.calm = Set(Self.screenTools)
        }
    }

    @Test("不带模型名、不传运行起始序号:默认参数")
    func bare() async throws {
        try await golden("bare") { rig in
            rig.model = ScriptedLoopModel([.say("好")])
            rig.modelName = nil
        }
    }
}
