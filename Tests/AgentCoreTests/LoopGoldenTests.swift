import Foundation
import Testing
@testable import AgentCore

/// 循环改成事件实例(ADR-0028 第 8 节第 1 步)的验收:只重排、行为不变。改循环之前先用旧代码跑一遍这组固定剧本,
/// 把每一步发出的请求、账上的每一条、播报的先后录成样本(`Fixtures/LoopGolden/`);之后每跑一遍都与样本逐字对照。
/// 样本过期要重录时设 `VELA_RECORD_LOOP_GOLDEN=1` 跑一次——重录等于换了基准,提交说明里要写明为什么行为该变。
@Suite("循环:改前改后的对照样本")
struct LoopGoldenTests {
    // MARK: - 样本文件

    private static let directory = URL(fileURLWithPath: #filePath)  // Tests/AgentCoreTests/本文件
        .deletingLastPathComponent().appendingPathComponent("Fixtures/LoopGolden")
    private static let recording = ProcessInfo.processInfo.environment["VELA_RECORD_LOOP_GOLDEN"] == "1"

    private func golden(_ name: String, _ build: (inout Rig) -> Void) async {
        var rig = Rig(model: Model([]))
        build(&rig)
        let actual = await Self.lines(rig)
        let url = Self.directory.appendingPathComponent("\(name).txt")
        if Self.recording {
            try? FileManager.default.createDirectory(at: Self.directory, withIntermediateDirectories: true)
            try? FileManager.default.removeItem(at: url)
            try? (actual.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
            return
        }
        let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        let recorded = text.split(separator: "\n", omittingEmptySubsequences: false).dropLast().map(String.init)
        #expect(actual == recorded)
    }

    // MARK: - 替身

    struct Boom: Error {}

    /// 一步的剧本:回一条(可带文字增量),或出错
    struct Beat: Sendable {
        var reply = AssistantMessage(text: "")
        var deltas: [String] = []
        var failure: (any Error)?

        static func say(_ text: String, deltas: [String] = []) -> Beat {
            var beat = Beat(reply: AssistantMessage(text: text))
            beat.deltas = deltas
            return beat
        }

        static func call(_ id: String, _ name: String, text: String = "", deltas: [String] = []) -> Beat {
            var beat = Beat(reply: AssistantMessage(text: text, calls: [ToolCall(id: id, name: name, args: ["q": "第 \(id) 次"])]))
            beat.deltas = deltas
            return beat
        }

        /// 一步里发多个调用
        static func calls(_ ids: [(String, String)], text: String = "") -> Beat {
            Beat(reply: AssistantMessage(text: text, calls: ids.map { ToolCall(id: $0.0, name: $0.1, args: [:]) }))
        }

        static let modelFails = Beat(failure: Boom())
        static let overflow = Beat(failure: ContextWindowExceeded(detail: "Prompt 超长"))
    }

    /// 按剧本逐次回复(剧本用完重复最后一条),记下每次完整请求;第 k 次请求时顺带做一件事
    final class Model: LanguageModel, @unchecked Sendable {
        private let lock = NSLock()
        private var beats: [Beat]
        private var seen: [ModelRequest] = []
        var onStep: @Sendable (Int) -> Void = { _ in }

        init(_ beats: [Beat]) { self.beats = beats }

        func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, Error> {
            let beat: Beat = lock.withLock {
                seen.append(request)
                return beats.count > 1 ? beats.removeFirst() : beats[0]
            }
            onStep(lock.withLock { seen.count })
            return AsyncThrowingStream { continuation in
                if let failure = beat.failure {
                    continuation.finish(throwing: failure)
                    return
                }
                for delta in beat.deltas { continuation.yield(.textDelta(delta)) }
                continuation.yield(.done(beat.reply))
                continuation.finish()
            }
        }

        var requests: [ModelRequest] { lock.withLock { seen } }
    }

    /// 按工具名安排结果;没安排的成功
    struct Tools: ToolExecuting {
        enum Behavior: Sendable {
            case ok(String)
            /// 执行前拦下(连环预算、前台守卫那一类)
            case refused(String)
            case failed(String)
            case gateDenied(String)
            case throwsOther
            /// 执行中被停止:以失败结果返回,不抛
            case cancelled(String)
        }

        let specs: [ToolSpec]
        var behavior: [String: Behavior] = [:]

        init(specs: [String], behavior: [String: Behavior] = [:]) {
            self.specs = specs.map { ToolSpec(name: $0, description: $0, parameters: []) }
            self.behavior = behavior
        }

        func execute(_ call: ToolCall) async throws -> ToolResult {
            switch behavior[call.name] ?? .ok("\(call.name) 完成") {
            case .ok(let detail): return .success(detail)
            case .refused(let detail): return ToolResult(effect: .refused, detail: detail)
            case .failed(let detail): return .failure(detail)
            case .gateDenied(let reason): throw GateDenied(reason: reason)
            case .throwsOther: throw Boom()
            case .cancelled(let detail):
                withUnsafeCurrentTask { $0?.cancel() }
                return .failure(detail)
            }
        }
    }

    /// 每步一条带序号的观察
    struct Screen: Sensing {
        func observe() async -> Observation { Observation(text: "屏") }
    }

    /// 按调用次数依次给出的现画结果(用完重复最后一个)
    final class ScriptedTail: RuntimeContextProviding, @unchecked Sendable {
        private let lock = NSLock()
        private var renders: [String]
        init(_ renders: [String]) { self.renders = renders }
        func render() async -> String {
            lock.withLock { renders.count > 1 ? renders.removeFirst() : renders[0] }
        }
    }

    /// 记下每次压缩检查的原因与那时的尾部;强制时盖掉第一条,步边界上第 `slimAt` 次检查盖掉第一个工具结果
    final class Compactor: Compacting, @unchecked Sendable {
        private let lock = NSLock()
        private var checks = 0
        private var seen: [String] = []
        let slimOnOverflow: Bool
        let slimAt: Set<Int>
        init(slimOnOverflow: Bool = false, slimAt: Set<Int> = []) {
            self.slimOnOverflow = slimOnOverflow
            self.slimAt = slimAt
        }

        func compact(_ ledger: Conversation, envelope: RequestEnvelope, reason: CompactionReason) async -> Conversation {
            lock.withLock {
                seen.append("compaction\t\(reason.rawValue)\t" + (envelope.runtimeContext.map { json($0) } ?? "null"))
            }
            switch reason {
            case .contextOverflow:
                guard slimOnOverflow else { return ledger }
                return (try? ledger.appendingReplacement(.user("〔短〕"), covering: [1])) ?? ledger
            case .stepBoundary:
                lock.withLock { checks += 1 }
                guard slimAt.contains(lock.withLock { checks }) else { return ledger }
                guard let first = ledger.entries.first(where: { if case .toolResult = $0.item { true } else { false } }) else {
                    return ledger
                }
                let short = ConversationItem.toolResult(callID: "c1", name: "look", result: .success("〔短〕"))
                return (try? ledger.appendingReplacement(short, covering: [first.seq])) ?? ledger
            }
        }

        var log: [String] { lock.withLock { seen } }
    }

    // MARK: - 跑一遍,录成行

    /// 一场剧本的配置
    private struct Rig {
        var model: any LanguageModel
        var tools: any ToolExecuting = Tools(specs: [])
        var sensors: (any Sensing)?
        var system = "sys"
        var maxSteps = 30
        var maxCallsPerTurn = 1
        var context: (any RuntimeContextProviding)?
        var memoryCatalog: (any RuntimeContextProviding)?
        var inbox: AgentInbox?
        var compactor: any Compacting = NoCompaction()
        var modelName: String? = "glm"
        var runFirstSeq: Int? = 1
        var start = Conversation(items: [.user("任务")])
    }

    /// 记播报的替身
    private final class Tape: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String] = []
        func add(_ event: LoopEvent) { lock.withLock { items.append(Self.describe(event)) } }
        var lines: [String] { lock.withLock { items } }

        private static func describe(_ event: LoopEvent) -> String {
            switch event {
            case .thinking(let step): "event\tthinking\t\(step)"
            case .textDelta(let text): "event\ttextDelta\t\(json(text))"
            case .executing(let step, let call): "event\texecuting\t\(step)\t\(json(call))"
            case .toolFinished(let call, let result): "event\ttoolFinished\t\(json(call))\t\(json(result))"
            case .appended(let entry): "event\tappended\t\(json(entry))"
            case .inputRead(let message, let seq): "event\tinputRead\t\(seq)\t\(json(message))"
            case .requestAppended(let entry): "event\trequestAppended\t\(json(entry))"
            case .compactionAppended(let entry): "event\tcompactionAppended\t\(json(entry))"
            }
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
        init(_ outcome: LoopOutcome) {
            finalText = outcome.finalText
            lastToolOK = outcome.lastToolOK
            hitStepLimit = outcome.hitStepLimit
            stuck = outcome.stuck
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

    private static func lines(_ rig: Rig) async -> [String] {
        let tape = Tape()
        var out: [String] = []
        let loop = AgentLoop(model: rig.model, tools: rig.tools, sensors: rig.sensors, system: rig.system, maxSteps: rig.maxSteps,
                             maxCallsPerTurn: rig.maxCallsPerTurn, context: rig.context, inbox: rig.inbox, compactor: rig.compactor,
                             modelName: rig.modelName, runFirstSeq: rig.runFirstSeq, memoryCatalog: rig.memoryCatalog)
        do {
            let outcome = try await loop.run(rig.start) { tape.add($0) }
            out.append("outcome\t" + json(OutcomeDump(outcome)))
            out += outcome.conversation.entries.map { "entry\t" + json($0) }
        } catch let aborted as LoopAborted {
            out.append("abort\t" + json(AbortDump(aborted)))
            out += aborted.conversation.entries.map { "entry\t" + json($0) }
        } catch {
            out.append("unexpected\t\(error)")
        }
        out += (rig.model as? Model)?.requests.enumerated().map { "request\t\($0.offset)\t" + json(RequestDump($0.element)) } ?? []
        out += tape.lines
        out += (rig.compactor as? Compactor)?.log ?? []
        return out
    }

    // MARK: - 剧本

    private static let screenTools = ["look", "click", "type_text"]

    @Test("纯对话:一轮收口")
    func talk() async {
        await golden("talk") { $0.model = Model([.say("十月十九")]) }
    }

    @Test("多步:每步重采观察,状态块与记忆目录每步现画,工具结果按调用 id 回喂")
    func multiStep() async {
        await golden("multiStep") { rig in
            rig.model = Model([.call("c1", "look", text: "先看", deltas: ["先", "看"]), .call("c2", "click"), .say("都办好了", deltas: ["好"])])
            rig.tools = Tools(specs: Self.screenTools)
            rig.sensors = Screen()
            rig.context = ScriptedTail(["状态一", "状态二", "状态三"])
            rig.memoryCatalog = ScriptedTail(["目录一", "目录二"])
        }
    }

    @Test("插队:执行中到的插话下一个步边界读到;模型收口时格里有话就再走一步")
    func steer() async {
        await golden("steer") { rig in
            let inbox = AgentInbox()
            let model = Model([.call("c1", "click"), .call("c2", "look"), .say("先回"), .say("再回")])
            model.onStep = { step in
                if step == 2 {
                    inbox.steer(InboxMessage(id: "s1", text: "插一句"))
                    inbox.steer(InboxMessage(id: "s2", text: "再插一句"))
                }
                if step == 3 { inbox.steer(InboxMessage(id: "s3", text: "第三句")) }
            }
            rig.model = model
            rig.tools = Tools(specs: Self.screenTools)
            rig.inbox = inbox
        }
    }

    @Test("上下文超长:强制压缩后重发,重发带同一份尾部")
    func overflow() async {
        await golden("overflow") { rig in
            rig.model = Model([.call("c1", "look"), .overflow, .say("完成")])
            rig.tools = Tools(specs: Self.screenTools)
            rig.sensors = Screen()
            rig.context = ScriptedTail(["状态"])
            rig.memoryCatalog = ScriptedTail(["目录"])
            rig.compactor = Compactor(slimOnOverflow: true)
        }
    }

    @Test("步边界瘦身:替换条目入账,之后重记一条请求配置")
    func slimAtBoundary() async {
        await golden("slimAtBoundary") { rig in
            rig.model = Model([.call("c1", "look"), .call("c2", "click"), .say("好")])
            rig.tools = Tools(specs: Self.screenTools)
            rig.sensors = Screen()
            rig.compactor = Compactor(slimAt: [2])
        }
    }

    @Test("连着被拦:第 3 步之后原地打转收口")
    func stuck() async {
        await golden("stuck") { rig in
            rig.model = Model([.call("c1", "click"), .call("c2", "click"), .call("c3", "click"), .call("c4", "click"), .say("收口")])
            rig.tools = Tools(specs: Self.screenTools, behavior: ["click": .refused("未执行:前台守卫拦下")])
        }
    }

    @Test("读进插话后重数:第 5 步收口")
    func stuckAfterSteer() async {
        await golden("stuckAfterSteer") { rig in
            let inbox = AgentInbox()
            let model = Model((1...6).map { .call("c\($0)", "click") } + [.say("收口")])
            model.onStep = { step in if step == 2 { inbox.steer(InboxMessage(id: "s", text: "换个做法")) } }
            rig.model = model
            rig.tools = Tools(specs: Self.screenTools, behavior: ["click": .refused("未执行:前台守卫拦下")])
            rig.inbox = inbox
        }
    }

    @Test("一步多个调用:只执行第一个,其余回未执行")
    func batchLimit() async {
        await golden("batchLimit") { rig in
            rig.model = Model([.calls([("a", "click"), ("b", "type_text")]), .say("好")])
            rig.tools = Tools(specs: Self.screenTools)
        }
    }

    @Test("同一步里调用 id 重复:改写成「原 id_序号」")
    func duplicateIDs() async {
        await golden("duplicateIDs") { rig in
            rig.model = Model([.call("x", "click"), .call("x", "look"), .say("好")])
            rig.tools = Tools(specs: Self.screenTools)
        }
    }

    @Test("模型出错:按模型出错收尾,带回已入账的部分")
    func modelError() async {
        await golden("modelError") { rig in
            rig.model = Model([.say("先说"), .modelFails])
            rig.sensors = Screen()
        }
    }

    @Test("工具抛错:这个调用与同批余下都配对,按工具出错收尾")
    func toolError() async {
        await golden("toolError") { rig in
            rig.model = Model([.calls([("a", "click"), ("b", "click")])])
            rig.tools = Tools(specs: Self.screenTools, behavior: ["click": .throwsOther])
            rig.maxCallsPerTurn = 2
        }
    }

    @Test("放行被拒:被拒的调用与同批余下都有配对结果")
    func gateDenied() async {
        await golden("gateDenied") { rig in
            rig.model = Model([.calls([("a", "click"), ("b", "click")])])
            rig.tools = Tools(specs: Self.screenTools, behavior: ["click": .gateDenied("终端里的回车需要放行")])
            rig.maxCallsPerTurn = 2
        }
    }

    @Test("执行中被停止:真实结果入账后按打断收尾")
    func cancelledDuringTool() async {
        await golden("cancelledDuringTool") { rig in
            rig.model = Model([.calls([("a", "click"), ("b", "click")])])
            rig.tools = Tools(specs: Self.screenTools, behavior: ["click": .cancelled("已被打断")])
            rig.maxCallsPerTurn = 2
        }
    }

    @Test("步数用尽:执行满 maxSteps 步后强制收口")
    func stepLimit() async {
        await golden("stepLimit") { rig in
            rig.model = Model([.call("c", "click", text: "再来")])
            rig.tools = Tools(specs: Self.screenTools)
            rig.maxSteps = 3
        }
    }

    @Test("前一个失败:后面的不执行")
    func blockedByFailure() async {
        await golden("blockedByFailure") { rig in
            rig.model = Model([.calls([("a", "click"), ("b", "look")], text: "做两件"), .say("好")])
            rig.tools = Tools(specs: Self.screenTools, behavior: ["click": .failed("没干成")])
            rig.maxCallsPerTurn = 2
        }
    }

    @Test("不带模型名、不传运行起始序号:默认参数")
    func bare() async {
        await golden("bare") { rig in
            rig.model = Model([.say("好")])
            rig.modelName = nil
            rig.runFirstSeq = nil
        }
    }
}
