import Foundation
@testable import AgentCore

// 循环测试共用的替身:按剧本回复的模型、按工具名安排结果的工具、每步一条观察的传感器、按次现画的尾部、会记日志的压缩口。
// 对照样本(`LoopGoldenTests`)与各点的测试(`LoopHooksTests`)都用它们,剧本才写得一样。

/// 一步的剧本:回一条(可带文字增量、结束原因、接口回报的用量),或出错
struct ScriptedBeat: Sendable {
    var reply = AssistantMessage(text: "")
    var deltas: [String] = []
    /// 接口回报的结束原因(ADR-0026 4.2):`length` = 输出被截断
    var finish: ModelFinishReason?
    /// 接口回报的用量(ADR-0026 第 3 节)
    var usage: TokenUsage?
    var failure: (any Error)?

    static func say(_ text: String, deltas: [String] = []) -> ScriptedBeat {
        var beat = ScriptedBeat(reply: AssistantMessage(text: text))
        beat.deltas = deltas
        return beat
    }

    /// 输出被截断的一条:带这些文字增量、这条回复、结束原因 `length`
    static func truncated(_ reply: AssistantMessage, deltas: [String]) -> ScriptedBeat {
        var beat = ScriptedBeat(reply: reply)
        beat.deltas = deltas
        beat.finish = .length
        return beat
    }

    static func call(_ id: String, _ name: String, text: String = "", deltas: [String] = []) -> ScriptedBeat {
        var beat = ScriptedBeat(reply: AssistantMessage(text: text, calls: [ToolCall(id: id, name: name, args: ["q": "第 \(id) 次"])]))
        beat.deltas = deltas
        return beat
    }

    /// 一步里发多个调用
    static func calls(_ ids: [(String, String)], text: String = "") -> ScriptedBeat {
        ScriptedBeat(reply: AssistantMessage(text: text, calls: ids.map { ToolCall(id: $0.0, name: $0.1, args: [:]) }))
    }

    static let modelFails = ScriptedBeat(failure: LoopGoldenTests.Boom())
    static let overflow = ScriptedBeat(failure: ContextWindowExceeded(detail: "Prompt 超长"))
}

/// 按剧本逐次回复(剧本用完重复最后一条),记下每次完整请求;第 k 次请求时顺带做一件事
final class ScriptedLoopModel: LanguageModel, @unchecked Sendable {
    private let lock = NSLock()
    private var beats: [ScriptedBeat]
    private var seen: [ModelRequest] = []
    var onStep: @Sendable (Int) -> Void = { _ in }

    init(_ beats: [ScriptedBeat]) { self.beats = beats }

    func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, Error> {
        let beat: ScriptedBeat = lock.withLock {
            seen.append(request)
            return beats.count > 1 ? beats.removeFirst() : beats[0]
        }
        onStep(lock.withLock { seen.count })
        return AsyncThrowingStream { continuation in
            if let failure = beat.failure {
                // 吐了字之后才断的(吐字后断流那一类):增量先到,再抛错
                for delta in beat.deltas { continuation.yield(.textDelta(delta)) }
                continuation.finish(throwing: failure)
                return
            }
            for delta in beat.deltas { continuation.yield(.textDelta(delta)) }
            if let finish = beat.finish { continuation.yield(.finished(finish)) }
            if let usage = beat.usage { continuation.yield(.usage(usage)) }
            continuation.yield(.done(beat.reply))
            continuation.finish()
        }
    }

    var requests: [ModelRequest] { lock.withLock { seen } }
}

/// 按工具名安排结果;没安排的成功。
/// `calm` 里的工具声明「不用先看最新屏幕」(只读工具、主 Agent 的工具那一类,可以几个排在同一步);
/// `parallel` 里的再声明「能同时跑」。其余按默认:要看最新屏幕、不能并行(ADR-0026 第 7 节)
struct ScriptedTools: ToolExecuting {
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

    init(specs: [String], behavior: [String: Behavior] = [:], calm: Set<String> = [], parallel: Set<String> = []) {
        self.specs = specs.map {
            ToolSpec(name: $0, description: $0, parameters: [],
                     needsFreshObservation: !(calm.contains($0) || parallel.contains($0)), runsConcurrently: parallel.contains($0))
        }
        self.behavior = behavior
    }

    func execute(_ call: ToolCall) async throws -> ToolResult {
        switch behavior[call.name] ?? .ok("\(call.name) 完成") {
        case .ok(let detail): return .success(detail)
        case .refused(let detail): return ToolResult(effect: .refused, detail: detail)
        case .failed(let detail): return .failure(detail)
        case .gateDenied(let reason): throw GateDenied(reason: reason)
        case .throwsOther: throw LoopGoldenTests.Boom()
        case .cancelled(let detail):
            withUnsafeCurrentTask { $0?.cancel() }
            return .failure(detail)
        }
    }
}

/// 每步一条带序号的观察
struct ScriptedScreen: Sensing {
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
final class ScriptedCompactor: Compacting, @unchecked Sendable {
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
            seen.append("compaction\t\(reason.rawValue)\t" + (envelope.runtimeContext.map { encodedJSON($0) } ?? "null"))
        }
        switch reason {
        case .manual:
            return ledger  // 循环不发手动压缩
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

/// 把 22 个事件按先后记下名字的测试挂钩。给结论的点一律交回没意见,只看先后(ADR-0028 第 8 节第 1 步的验收用)
final class EventTrail: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []

    private func note(_ event: some LoopEvent) { lock.withLock { items.append(type(of: event).name) } }
    var all: [String] { lock.withLock { items } }

    @discardableResult
    func register(on events: LoopEvents, hook: String = "记事") -> EventTrail {
        events.on(hook) { [weak self] (event: RunDidStart) in self?.note(event) }
        events.on(hook) { [weak self] (event: InputDidArrive) -> AddedEntries in
            self?.note(event)
            return .noOpinion
        }
        events.on(hook) { [weak self] (event: StepBoundary) -> StepDecision in
            self?.note(event)
            return .noOpinion
        }
        events.on(hook) { [weak self] (event: CompactionWillRun) -> CompactionDecision in
            self?.note(event)
            return .noOpinion
        }
        events.on(hook) { [weak self] (event: ObservationWillRecord) -> ObservationEdit in
            self?.note(event)
            return .noOpinion
        }
        events.on(hook) { [weak self] (event: RequestWillSend) -> RequestControls in
            self?.note(event)
            return event.controls
        }
        events.on(hook) { [weak self] (event: RequestDidFail) -> RetryDecision in
            self?.note(event)
            return .noOpinion
        }
        events.on(hook) { [weak self] (event: ReplyWillRecord) -> ReplyEdit in
            self?.note(event)
            return .noOpinion
        }
        events.on(hook) { [weak self] (event: PlanCalls) -> CallPlan in
            self?.note(event)
            return CallPlan(of: event.calls.count)
        }
        events.on(hook) { [weak self] (event: CallWillExecute) -> CallBlock in
            self?.note(event)
            return .noOpinion
        }
        events.on(hook) { [weak self] (event: ResultWillRecord) -> ResultEdit in
            self?.note(event)
            return .noOpinion
        }
        events.on(hook) { [weak self] (event: TurnWillEnd) -> TurnEndDecision in
            self?.note(event)
            return .noOpinion
        }
        events.on(hook) { [weak self] (event: TurnDidEnd) in self?.note(event) }
        events.on(hook) { [weak self] (event: RunDidEnd) in self?.note(event) }
        events.on(hook) { [weak self] (event: Thinking) in self?.note(event) }
        events.on(hook) { [weak self] (event: TextDelta) in self?.note(event) }
        events.on(hook) { [weak self] (event: Executing) in self?.note(event) }
        events.on(hook) { [weak self] (event: ToolFinished) in self?.note(event) }
        events.on(hook) { [weak self] (event: Appended) in self?.note(event) }
        events.on(hook) { [weak self] (event: InputRead) in self?.note(event) }
        events.on(hook) { [weak self] (event: RequestAppended) in self?.note(event) }
        events.on(hook) { [weak self] (event: CompactionAppended) in self?.note(event) }
        return self
    }

    /// 二十二个事件的名字
    static let every: [String] = [
        RunDidStart.name, InputDidArrive.name, StepBoundary.name, CompactionWillRun.name, ObservationWillRecord.name,
        RequestWillSend.name, RequestDidFail.name, ReplyWillRecord.name, PlanCalls.name, CallWillExecute.name,
        ResultWillRecord.name, TurnWillEnd.name, TurnDidEnd.name, RunDidEnd.name,
        Thinking.name, TextDelta.name, Executing.name, ToolFinished.name, Appended.name, InputRead.name,
        RequestAppended.name, CompactionAppended.name,
    ]
}

/// 排好键的 JSON(记行用)
func encodedJSON(_ value: some Encodable) -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    return String(decoding: (try? encoder.encode(value)) ?? Data("编码失败".utf8), as: UTF8.self)
}

/// 能被 @Sendable 闭包改的一格
final class Box<Value>: @unchecked Sendable {
    var value: Value?
}
