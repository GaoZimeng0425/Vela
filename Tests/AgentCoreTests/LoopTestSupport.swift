import Foundation
import SessionCore
import Testing
@testable import AgentCore

// 循环测试共用的替身:按剧本回复的模型、按工具名安排结果的工具、每步一条观察的传感器、按次现画的尾部、会记日志的压缩口。
// 对照样本(`LoopGoldenTests`)与各点的测试(`LoopHooksTests`)都用它们,剧本才写得一样。
// 循环改成往会话日志追加事件(ADR-0033 第 11.3 节)之后,这里还放开一场会话、给它种历史、读日志的小工具。

/// 一步的剧本:回一条(可带文字增量、结束原因、接口回报的用量),或出错
struct ScriptedBeat: Sendable {
    var reply = AgentCore.AssistantMessage(text: "")
    var deltas: [String] = []
    /// 接口回报的结束原因(ADR-0026 4.2):`length` = 输出被截断
    var finish: ModelFinishReason?
    /// 接口回报的用量(ADR-0026 第 3 节)
    var usage: AgentCore.TokenUsage?
    var failure: (any Error)?

    static func say(_ text: String, deltas: [String] = []) -> ScriptedBeat {
        var beat = ScriptedBeat(reply: AgentCore.AssistantMessage(text: text))
        beat.deltas = deltas
        return beat
    }

    /// 输出被截断的一条:带这些文字增量、这条回复、结束原因 `length`
    static func truncated(_ reply: AgentCore.AssistantMessage, deltas: [String]) -> ScriptedBeat {
        var beat = ScriptedBeat(reply: reply)
        beat.deltas = deltas
        beat.finish = .length
        return beat
    }

    static func call(_ id: String, _ name: String, text: String = "", deltas: [String] = []) -> ScriptedBeat {
        var beat = ScriptedBeat(reply: AgentCore.AssistantMessage(text: text, calls: [ToolCall(id: id, name: name, args: ["q": "第 \(id) 次"])]))
        beat.deltas = deltas
        return beat
    }

    /// 一步里发多个调用
    static func calls(_ ids: [(String, String)], text: String = "") -> ScriptedBeat {
        ScriptedBeat(reply: AgentCore.AssistantMessage(text: text, calls: ids.map { ToolCall(id: $0.0, name: $0.1, args: [:]) }))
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

/// 记下每次压缩检查的原因与那时的尾部;强制时盖掉第一条用户的话,步边界上第 `slimAt` 次检查盖掉第一个工具结果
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

    func compact(_ session: SessionLog, turn: Int?, envelope: RequestEnvelope, reason: CompactionReason) async -> Bool {
        lock.withLock {
            seen.append("compaction\t\(reason.rawValue)\t" + (envelope.runtimeContext.map { encodedJSON($0) } ?? "null"))
        }
        do {
            switch reason {
            case .manual:
                return false // 循环不发手动压缩
            case .contextOverflow:
                guard slimOnOverflow else { return false }
                return try replaceFirstUserMessage(in: session, with: "〔短〕")
            case .stepBoundary:
                lock.withLock { checks += 1 }
                guard slimAt.contains(lock.withLock { checks }) else { return false }
                return try shortenFirstToolResult(in: session)
            }
        } catch {
            Issue.record("测试压缩口追加替换失败:\(error)")
            return false
        }
    }

    var log: [String] { lock.withLock { seen } }
}

/// 把第一个工具结果换成短版(surface 替换盖自己,只改内容)
private func shortenFirstToolResult(in session: SessionLog) throws -> Bool {
    for node in try session.surface().nodes {
        guard case .toolResult(let data)? = session.eventAt(seq: node)?.data else { continue }
        try session.append(.toolResult(ToolResultData(
            turn: data.turn, step: data.step,
            message: ToolResultMessage(id: data.message.id, content: [.text(TextBlock(text: "〔短〕"))],
                                       source: data.message.source, toolCallId: data.message.toolCallId,
                                       isError: data.message.isError),
            meta: data.meta)),
        surfaceOp: .replace(startSeq: node, endSeq: node), sourceEventSeqs: [node])
        return true
    }
    return false
}

/// 把 22 个事件按先后记下名字的测试挂钩。给结论的点一律交回没意见,只看先后(ADR-0028 第 8 节第 1 步的验收用)。
/// 入账、读进输入、请求配置入账、压缩入账四种播报已退役(ADR-0033 第 11.3 节「八种播报」),循环不再发它们;
/// 这里仍挂上,断言里出现它们就是错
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
        return self
    }

    /// 还在发的十八个事件的名字
    static let every: [String] = [
        RunDidStart.name, InputDidArrive.name, StepBoundary.name, CompactionWillRun.name, ObservationWillRecord.name,
        RequestWillSend.name, RequestDidFail.name, ReplyWillRecord.name, PlanCalls.name, CallWillExecute.name,
        ResultWillRecord.name, TurnWillEnd.name, TurnDidEnd.name, RunDidEnd.name,
        Thinking.name, TextDelta.name, Executing.name, ToolFinished.name,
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

// MARK: - 会话

/// 测试里的一场会话:日志加接在它上面的收件口。接线与生产同一个形状(登记处先登记收件口投影,再由 store 建会话)
struct TestWorld {
    let store: SessionStore
    let registry: SessionProjectionRegistry
    let session: SessionLog
    let inbox: SessionCore.AgentInbox
}

func makeWorld() throws -> TestWorld {
    let store = SessionStore()
    let registry = SessionProjectionRegistry(store: store)
    let handle = try registry.register(InboxProjection())
    let session = try store.create("test-\(UUID().uuidString.prefix(8))")
    return TestWorld(store: store, registry: registry, session: session,
                     inbox: SessionCore.AgentInbox(session: session, handle: handle))
}

/// 只要一场会话、不要收件口
func makeSession() throws -> SessionLog {
    try makeWorld().session
}

/// 按日志复原每一条有回复的请求(「日志折到那一步 + 请求头」,ADR-0024 4.8 第 9 条):那一刻给模型的历史条目、
/// 那时生效的请求头里的工具清单与控制项、紧排在回复前面的请求尾部。工具的参数按名字排(日志里的形状)
func restoredRequests(_ session: SessionLog) throws -> [ModelRequest] {
    let events = session.snapshotEvents()
    var requests: [ModelRequest] = []
    var header: EpochHeader?
    var tail: (text: String?, thinking: Bool?)?
    for event in events {
        switch event.data {
        case .requestHeader(let data):
            header = data.header
        case .plugin(let record) where record.type == VelaRecordType.requestTail.rawValue:
            if case .object(let payload) = record.data {
                var thinking: Bool?
                if case .bool(let on)? = payload["thinking"] { thinking = on }
                // 发出去的整条尾部:每步都会变的在前、不常变的在后,中间换行
                let steady = [payload["memoryCatalog"]?.stringValue, payload["steadyTail"]?.stringValue]
                    .compactMap { $0 }.joined(separator: "\n")
                let text = [payload["runtimeContext"]?.stringValue, steady.isEmpty ? nil : steady]
                    .compactMap { $0 }.joined(separator: "\n")
                tail = (text.isEmpty ? nil : text, thinking)
            }
        case .assistantMessage:
            let config = header?.config
            let controls = RequestControls(maxOutputTokens: config?.maxTokens, thinking: tail?.thinking,
                                           thinkingEffort: config?.reasoningEffort)
            // 系统提示词是那一刻面上开头那条,不是最后一条 system/message(之后还有追加的更新,ADR-0026 第 22 节)
            let system = try SessionRequestAssembly.systemPrompt(before: event.seq, in: session, events: events)
            requests.append(ModelRequest(system: system ?? "", items: try SessionRequestAssembly.items(before: event.seq, in: session, events: events),
                                         tools: (header?.tools ?? []).map(SessionRequestAssembly.spec(of:)),
                                         runtimeContext: tail?.text, controls: controls, sessionID: session.id))
        default:
            break
        }
    }
    return requests
}

/// 一条请求的尾部原文(`vela/request-tail`)
struct TailRecord: Equatable {
    /// 每步都会变的那一段(状态块)
    var perStep: String?
    var catalog: String?
    var steady: String?
    var thinking: Bool?
}

/// 每条请求的尾部原文,按先后
func requestTails(_ session: SessionLog) -> [TailRecord] {
    session.events(of: "vela/request-tail").compactMap { event in
        guard case .plugin(let record) = event.data, case .object(let payload) = record.data else { return nil }
        var thinking: Bool?
        if case .bool(let on)? = payload["thinking"] { thinking = on }
        return TailRecord(perStep: payload["runtimeContext"]?.stringValue, catalog: payload["memoryCatalog"]?.stringValue,
                          steady: payload["steadyTail"]?.stringValue, thinking: thinking)
    }
}

/// 把这场会话里第一句用户的话换成另一句(surface 替换,压缩短版的样子);没有可换的返回 false
@discardableResult
func replaceFirstUserMessage(in session: SessionLog, with text: String) throws -> Bool {
    for node in try session.surface().nodes {
        guard case .userMessage(let message)? = session.eventAt(seq: node)?.data, message.source == .user else { continue }
        try session.append(.userMessage(UserMessage(id: UUID().uuidString, content: [.text(TextBlock(text: text))], source: .user)),
                           surfaceOp: .replace(startSeq: node, endSeq: node), sourceEventSeqs: [node])
        return true
    }
    return false
}

/// 照循环入账的形状给一场会话种下几条历史(测试的起始历史):用户的话、回复、工具结果、观察。
/// 种完给模型看的历史与这些条目相比只少被换下的旧观察
func seededSession(_ items: [ConversationItem]) throws -> SessionLog {
    let session = try makeSession()
    try session.seed(items)
    return session
}

extension SessionCore.AgentInbox {
    /// 往插队格放一句(id 省略时现生成)
    func steer(_ text: String, id: String? = nil) throws {
        try append(.nextStep, UserMessage(id: id ?? UUID().uuidString, content: [.text(TextBlock(text: text))], source: .user))
    }

    /// 插队格里还有没有话
    var hasSteer: Bool { (try? nextStep.isEmpty) == false }

    /// 放不进也不报(替身的钩子里用)
    func trySteer(_ text: String, id: String? = nil) {
        try? steer(text, id: id)
    }

    /// 往排队格放一句(id 省略时现生成)
    func followUp(_ text: String, id: String? = nil) throws {
        try append(.nextTurn, UserMessage(id: id ?? UUID().uuidString, content: [.text(TextBlock(text: text))], source: .user))
    }
}

extension SessionLog {
    /// 照循环入账的形状种下几条历史:用户的话、回复(带它发出的调用)、工具结果、观察(每份都追加)
    func seed(_ items: [ConversationItem]) throws {
        var step = 0
        for item in items {
            switch item {
            case .user(let text), .userWithImages(let text, _):
                try append(.userMessage(UserMessage(id: UUID().uuidString, content: [.text(TextBlock(text: text))], source: .user)),
                           surfaceOp: .append)
            case .observation(let observation):
                step += 1
                var payload: [String: JSONValue] = ["text": .string(observation.text), "capturedAt": .number(observation.capturedAt)]
                var content: [ContentBlock] = []
                if let jpeg = observation.imageJPEG, !jpeg.isEmpty {
                    let name = "tool-\(seq.value).jpg"
                    payload["image"] = .string(name)
                    content.append(.image(ImageBlock(attachment: ImageAttachmentRef(
                        attachmentId: name, mediaType: "image/jpeg", bytes: 0, width: 0, height: 0), offloaded: true)))
                }
                try append(.plugin(PluginRecord(type: VelaRecordType.observation.rawValue, data: .object(payload))))
                content.append(.text(TextBlock(text: observation.text)))
                try append(.userMessage(UserMessage(id: UUID().uuidString, content: content,
                                                    source: .runtimeContext(RuntimeContextMessageSource()))),
                           surfaceOp: .append)
            case .assistant(let reply):
                step += 1
                try append(.assistantMessage(AssistantMessageData(
                    turn: 1, step: step,
                    message: SessionCore.AssistantMessage(id: UUID().uuidString, content: SessionRequestAssembly.content(of: reply),
                                                          source: ModelMessageSource(provider: "test", model: "test")),
                    stream: [])), surfaceOp: .append)
                for call in reply.calls {
                    try append(.toolCall(ToolCallData(turn: 1, step: step, callId: call.id, name: call.name,
                                                      arguments: call.arguments.encoded())))
                }
            case .toolResult(let callID, let name, let result):
                var meta: [String: JSONValue] = [:]
                if let effect = result.effect { meta["effect"] = .string(SessionRequestAssembly.effectName(effect)) }
                try append(.toolResult(ToolResultData(
                    turn: 1, step: step,
                    message: ToolResultMessage(id: UUID().uuidString, content: [.text(TextBlock(text: result.detail))],
                                               source: ToolMessageSource(callId: callID), toolCallId: callID,
                                               isError: result.ok ? nil : true),
                    meta: meta.isEmpty ? nil : .object(meta))), surfaceOp: .append)
            }
        }
    }

    /// 全部事件
    var events: [SessionEvent] { snapshotEvents() }

    /// 事件类型的简写(断言序列用),如 `turn/start`
    var kinds: [String] { snapshotEvents().map(\.type) }

    func events(of type: String) -> [SessionEvent] { snapshotEvents().filter { $0.type == type } }

    /// 用户的话(`user/message`,含挂钩追加的),按先后;观察不算
    var userTexts: [String] {
        events(of: "user/message").compactMap { event in
            if case .userMessage(let message) = event.data, message.source != .runtimeContext(RuntimeContextMessageSource()) {
                return SessionRequestAssembly.text(of: message.content)
            }
            return nil
        }
    }

    /// 日志里入账过的每一条消息,按先后(含后来被盖掉的):用户的话、观察、回复、工具结果
    var loggedItems: [ConversationItem] {
        let events = snapshotEvents()
        var names: [String: String] = [:]
        var items: [ConversationItem] = []
        for event in events {
            switch event.data {
            case .assistantMessage(let data):
                for block in data.message.content {
                    if case .toolCall(let call) = block { names[call.id] = call.name }
                }
                items.append(.assistant(SessionRequestAssembly.reply(from: data.message.content)))
            case .toolResult(let data):
                let id = data.message.toolCallId
                var effect: ActionEffect?
                if case .object(let meta)? = data.meta, let raw = meta["effect"]?.stringValue {
                    effect = SessionRequestAssembly.effect(named: raw)
                }
                items.append(.toolResult(callID: id, name: names[id] ?? "",
                                         result: ToolResult(ok: data.message.isError != true,
                                                            detail: SessionRequestAssembly.text(of: data.message.content), effect: effect)))
            case .userMessage(let message):
                if case .runtimeContext = message.source {
                    items.append(.observation(SessionRequestAssembly.selfObservation(
                        message: message, event: event, events: events, session: id, images: NoSessionImages())))
                } else {
                    items.append(.user(SessionRequestAssembly.text(of: message.content)))
                }
            default: break
            }
        }
        return items
    }

    /// 给模型的历史条目(按 surface 折出来,与发请求时带到的一样)
    var modelItems: [ConversationItem] {
        (try? SessionRequestAssembly.history(of: self, images: NoSessionImages()).items) ?? []
    }

    /// 日志里的工具结果,按先后:调用 id、工具名(取自发出它的那条回复)、结果
    var toolResults: [(id: String, name: String, result: ToolResult)] {
        var names: [String: String] = [:]
        var results: [(id: String, name: String, result: ToolResult)] = []
        for event in snapshotEvents() {
            switch event.data {
            case .assistantMessage(let data):
                for block in data.message.content {
                    if case .toolCall(let call) = block { names[call.id] = call.name }
                }
            case .toolResult(let data):
                let id = data.message.toolCallId
                if let item = SessionRequestAssembly.item(of: event), case .toolResult(let callID, _, let result) = item {
                    results.append((callID, names[id] ?? "", result))
                }
            default: break
            }
        }
        return results
    }
}
