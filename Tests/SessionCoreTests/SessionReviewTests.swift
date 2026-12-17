import Foundation
import Testing
@testable import SessionCore

// 第 1 步独立评审(2026-12-18)的修复与补测:每条测试钉一条评审发现,或一处评审指出没有测试覆盖的规矩。

/// 跑一段会抛错的代码,把错误的文本带出来给断言;没抛返回 nil。
func failureText(_ body: () throws -> Void) -> String? {
    do {
        try body()
        return nil
    } catch {
        return "\(error)"
    }
}

private struct FlushFailure: Error, CustomStringConvertible {
    let id: Int
    var description: String { "flush-\(id)" }
}

@Suite("评审修复:解码不崩、不认识的放行")
struct SessionReviewDecodeTests {
    private let decoder = JSONDecoder()
    private let encoder = JSONEncoder()

    @Test("超出 Int 范围的序号数字抛错,不让进程崩:sourceEventSeqs 与 replace 的两端")
    func oversizedSeqThrowsInsteadOfTrapping() {
        let viaSources = #"{"type":"user/message","seq":1,"time":1,"data":{"id":"u1","role":"user","content":[],"source":{"kind":"user"}},"surfaceOp":"append","sourceEventSeqs":[9223372036854775808]}"#
        #expect(throws: DecodingError.self) {
            try decoder.decode(SessionEvent.self, from: Data(viaSources.utf8))
        }
        let viaReplace = #"{"type":"user/message","seq":1,"time":1,"data":{"id":"u1","role":"user","content":[],"source":{"kind":"user"}},"surfaceOp":{"op":"replace","startSeq":9223372036854775808,"endSeq":0}}"#
        let text = failureText { _ = try decoder.decode(SessionEvent.self, from: Data(viaReplace.utf8)) }
        #expect(text?.contains("invalid replace surfaceOp") == true)
    }

    @Test("信封里超出 Int 范围的 seq 抛错")
    func oversizedEnvelopeSeqThrows() {
        let json = #"{"type":"turn/start","seq":9223372036854775808,"time":0,"data":{"turn":0}}"#
        #expect(throws: (any Error).self) {
            try decoder.decode(SessionEvent.self, from: Data(json.utf8))
        }
    }

    @Test("信封只认七个键:多出来的键拒绝重建")
    func envelopeRejectsUnknownKeys() {
        let json = #"{"type":"turn/start","seq":0,"time":0,"data":{"turn":0},"trace":"x"}"#
        let text = failureText { _ = try decoder.decode(SessionEvent.self, from: Data(json.utf8)) }
        #expect(text?.contains("invalid event envelope") == true)
    }

    @Test("surfaceOp 报错分两档:根本不是 append 也不是对象;是对象但不是合法的 replace")
    func surfaceOpErrorsHaveTwoTiers() {
        let prefix = #"{"type":"user/message","seq":0,"time":0,"data":{"id":"u1","role":"user","content":[],"source":{"kind":"user"}},"surfaceOp":"#
        let notObject = failureText { _ = try decoder.decode(SessionEvent.self, from: Data((prefix + "\"prepend\"}").utf8)) }
        #expect(notObject?.contains(#"session event "user/message" carries an invalid surfaceOp"#) == true)
        let badReplace = failureText { _ = try decoder.decode(SessionEvent.self, from: Data((prefix + #"{"op":"move","startSeq":0,"endSeq":0}}"#).utf8)) }
        #expect(badReplace?.contains("carries an invalid replace surfaceOp") == true)
    }

    @Test("不认识的取消原因照 DSH 放行:kind 与全部字段原样往返")
    func unknownCancelCauseKept() throws {
        let json = #"{"type":"turn/end","seq":1,"time":1700000000001,"data":{"turn":0,"reason":{"kind":"aborted","reason":{"kind":"timeout","ms":5}}}}"#
        let event = try decoder.decode(SessionEvent.self, from: Data(json.utf8))
        guard case .turnEnd(let data) = event.data, case .aborted(.unknown(let kind, let fields)) = data.reason else { return }
        #expect(kind == "timeout")
        #expect(fields == .object(["kind": .string("timeout"), "ms": .number(5)]))
        #expect(try decoder.decode(SessionEvent.self, from: try encoder.encode(event)) == event)
    }

    @Test("不认识的内容块照 DSH 放行:整个对象原样往返;系统消息带段归属时不认它")
    func unknownContentBlockKept() throws {
        let json = #"{"type":"user/message","seq":0,"time":0,"data":{"id":"u1","role":"user","content":[{"type":"vela/audio","ref":"a1","seconds":3}],"source":{"kind":"user"}},"surfaceOp":"append"}"#
        let event = try decoder.decode(SessionEvent.self, from: Data(json.utf8))
        guard case .userMessage(let message) = event.data, case .unknown(let type, let fields) = message.content[0] else { return }
        #expect(type == "vela/audio")
        #expect(fields == .object(["type": .string("vela/audio"), "ref": .string("a1"), "seconds": .number(3)]))
        #expect(try decoder.decode(SessionEvent.self, from: try encoder.encode(event)) == event)
        // 系统消息带段归属时内容必须全是文本块(validation.ts:240-243),不认识的块过不了。
        let system = #"{"type":"system/message","seq":0,"time":0,"data":{"turn":0,"step":0,"message":{"id":"s1","role":"system","content":[{"type":"vela/audio","ref":"a1"}],"source":{"kind":"system-prompt","sections":[{"name":"a","state":"active","order":0,"contentIndex":0}]}}},"surfaceOp":"append"}"#
        #expect(throws: SessionError.self) {
            _ = try SessionLog(id: "s", seed: [try decoder.decode(SessionEvent.self, from: Data(system.utf8))])
        }
    }
}

@Suite("评审修复:追加时补上类型系统挡不住的校验")
struct SessionReviewAppendTests {
    @Test("消息的角色必须和事件的类型一致,来源的种类必须和角色一致")
    func roleAndSourceKindAreBound() throws {
        let log = try SessionLog(id: "s")
        var wrongRole = makeUser("你好")
        wrongRole.role = "assistant"
        #expect(throws: SessionError.self) { try log.append(.userMessage(wrongRole), surfaceOp: .append) }

        var wrongKind = ModelMessageSource(provider: "p", model: "m")
        wrongKind.kind = "event"
        #expect(throws: SessionError.self) {
            try log.append(.assistantMessage(AssistantMessageData(turn: 0, step: 0, message: AssistantMessage(id: "a", content: [], source: wrongKind), stream: [])),
                           surfaceOp: .append)
        }
        var wrongToolKind = ToolMessageSource(callId: "c1")
        wrongToolKind.kind = "model"
        #expect(throws: SessionError.self) {
            try log.append(.toolResult(ToolResultData(turn: 0, step: 0, message: ToolResultMessage(id: "t", content: [], source: wrongToolKind))), surfaceOp: .append)
        }
        var wrongSystemKind = SystemPromptMessageSource()
        wrongSystemKind.kind = "user"
        #expect(throws: SessionError.self) {
            try log.append(.systemMessage(SystemMessageData(turn: 0, step: 0, message: SystemMessage(id: "s", content: [], source: wrongSystemKind))), surfaceOp: .append)
        }
        #expect(log.seq.value == 0)
    }

    @Test("只写 true 的标记出现即必须为 true:追加时拒,不留到做种子时才炸")
    func trueOnlyMarkersRejectedAtAppend() throws {
        let log = try SessionLog(id: "s")
        #expect(throws: SessionError.self) {
            try log.append(.assistantMessage(AssistantMessageData(turn: 0, step: 0, message: makeAssistant("回复"), stream: [], interrupted: false)),
                           surfaceOp: .append)
        }
        #expect(throws: SessionError.self) {
            try log.append(.sessionEndSeed(SessionEndSeedData(inherited: false)))
        }
        #expect(throws: SessionError.self) {
            try log.append(.requestHeader(RequestHeaderData(header: makeHeader(), reason: .initial, startsSeries: false)))
        }
        var header = makeHeader()
        header.adapterDefaults = LlmCallConfigAdapterDefaults(reasoningEffort: false)
        #expect(throws: SessionError.self) {
            try log.append(.requestHeader(RequestHeaderData(header: header, reason: .initial)))
        }
        #expect(throws: SessionError.self) {
            try log.append(.compactionSummary(CompactionSummaryData(
                compactionId: "k", summary: [], shadowedRange: ShadowedRange(start: try SessionSeq(0), end: try SessionSeq(0)),
                shadowedSeqs: [], shadowedTokenCount: 0, provider: "p", model: "m", llmStreamCall: true)))
        }
        // 图片块的 offloaded 同理。
        let image = #"{"type":"user/message","seq":0,"time":0,"data":{"id":"u1","role":"user","content":[{"type":"image","attachment":{"attachmentId":"a","mediaType":"image/jpeg","bytes":10,"width":1,"height":2},"offloaded":false}],"source":{"kind":"user"}},"surfaceOp":"append"}"#
        let event = try JSONDecoder().decode(SessionEvent.self, from: Data(image.utf8))
        #expect(throws: SessionError.self) { try log.append(event.data, surfaceOp: .append) }
        #expect(log.seq.value == 0)
    }

    @Test("系统消息的段归属:contentIndex 越界、段名重复都被拒")
    func systemSectionAttributionIsValidated() throws {
        let log = try SessionLog(id: "s")
        let outOfRange = SystemPromptMessageSource(sections: [SystemPromptSection(name: "a", state: .active(order: 0, contentIndex: 3))])
        #expect(throws: SessionError.self) {
            try log.append(.systemMessage(SystemMessageData(turn: 0, step: 0, message: SystemMessage(id: "s", content: [ContentBlock.text(TextBlock(text: "指令"))], source: outOfRange))),
                           surfaceOp: .append)
        }
        let duplicated = SystemPromptMessageSource(sections: [
            SystemPromptSection(name: "a", state: .active(order: 0, contentIndex: 0)),
            SystemPromptSection(name: "a", state: .retired),
        ])
        #expect(throws: SessionError.self) {
            try log.append(.systemMessage(SystemMessageData(turn: 0, step: 0, message: SystemMessage(id: "s", content: [ContentBlock.text(TextBlock(text: "指令"))], source: duplicated))),
                           surfaceOp: .append)
        }
    }
}

@Suite("评审修复:种子的边界与整段快照")
struct SessionReviewSeedTests {
    private func event(_ seq: Int, _ data: SessionEventData, surfaceOp: SurfaceOp? = nil) -> SessionEvent {
        SessionEvent(seq: SessionSeq(unvalidated: seq), time: Int64(seq), data: data, surfaceOp: surfaceOp)
    }

    private func seededHeader() -> SessionHeader {
        buildSessionHeader("s", SessionHeaderMeta(isSeeded: true))
    }

    @Test("种子的 seq 必须从 0 连续")
    func seedMustBeContiguousFromZero() {
        #expect(throws: SessionError.self) {
            _ = try SessionLog(id: "s", seed: [event(1, .turnStart(TurnStartData(turn: 0)))])
        }
    }

    @Test("继承切点的六条拒绝:缺种子、缺前缀长度、未 seeded 却带前缀、越界、既不等前缀又无标记、标记不是最后一个")
    func inheritedCutRejections() {
        #expect(throws: SessionError.self) { _ = try SessionLog(id: "s", header: seededHeader()) }
        #expect(throws: SessionError.self) { _ = try SessionLog(id: "s", seed: [], header: seededHeader()) }
        #expect(throws: SessionError.self) { _ = try SessionLog(id: "s", inheritedEventCount: SessionLogOffset(unvalidated: 1)) }
        let prefix = [event(0, .turnStart(TurnStartData(turn: 0)))]
        #expect(throws: SessionError.self) {
            _ = try SessionLog(id: "s", seed: prefix, header: seededHeader(), inheritedEventCount: SessionLogOffset(unvalidated: 5))
        }
        #expect(throws: SessionError.self) {
            _ = try SessionLog(id: "s", seed: prefix, header: seededHeader(), inheritedEventCount: SessionLogOffset(unvalidated: 0))
        }
        let doubleMarker = [event(0, .sessionEndSeed(SessionEndSeedData(inherited: true))), event(1, .sessionEndSeed(SessionEndSeedData(inherited: true)))]
        #expect(throws: SessionError.self) {
            _ = try SessionLog(id: "s", seed: doubleMarker, header: seededHeader(), inheritedEventCount: SessionLogOffset(unvalidated: 0))
        }
    }

    @Test("种子边界的当前 LLM 形状:请求头缺 provider/model 被拒")
    func seedChecksCurrentLlmShape() {
        let bare = event(0, .requestHeader(RequestHeaderData(header: EpochHeader(config: LlmCallConfig(provider: "", model: "")), reason: .initial)))
        #expect(throws: SessionError.self) { _ = try SessionLog(id: "s", seed: [bare]) }
    }

    @Test("种子被 surface 拒绝时报错带位置前缀")
    func seedSurfaceErrorCarriesIndex() {
        let replacing = event(0, .userMessage(makeUser("你好")), surfaceOp: .replace(startSeq: SessionSeq(unvalidated: 0), endSeq: SessionSeq(unvalidated: 0)))
        let text = failureText { _ = try SessionLog(id: "s", seed: [replacing]) }
        #expect(text?.hasPrefix("invalid seed event at index 0:") == true)
    }

    @Test("整段快照的缓存在追加后作废:追加前拿到的快照不随之变,追加后拿到的是新的")
    func wholeSnapshotCacheIsInvalidatedByAppend() throws {
        let log = try SessionLog(id: "s")
        try appendTurnStart(log, turn: 0)
        let before = log.snapshotEvents()
        try appendTurnEnd(log, turn: 0)
        #expect(before.count == 1)
        #expect(log.snapshotEvents().count == 2)
    }
}

@Suite("评审修复:补收尾的一条细则")
struct SessionReviewRepairTests {
    @Test("不是 append 出身的 tool/result 不结算待定的调用")
    func replacementResultDoesNotSettlePendingCall() throws {
        func event(_ seq: Int, _ data: SessionEventData, surfaceOp: SurfaceOp? = nil, sources: [SessionSeq]? = nil) -> SessionEvent {
            SessionEvent(seq: SessionSeq(unvalidated: seq), time: 0, data: data, surfaceOp: surfaceOp, sourceEventSeqs: sources)
        }
        let events = [
            event(0, .turnStart(TurnStartData(turn: 0))),
            event(1, .stepStart(StepStartData(turn: 0, step: 0))),
            event(2, .assistantMessage(AssistantMessageData(turn: 0, step: 0, message: makeAssistant("", calls: [ToolCallBlock(id: "c1", name: "read", arguments: "{}")]), stream: [])), surfaceOp: .append),
            event(3, .toolCall(ToolCallData(turn: 0, step: 0, callId: "c1", name: "read", arguments: "{}"))),
            // 一条替换出身的结果(repair.ts:139-142 只认 append 出身的)。
            event(4, .toolResult(ToolResultData(turn: 0, step: 0, message: makeToolResult("c1", "结果"))),
                  surfaceOp: .replace(startSeq: SessionSeq(unvalidated: 3), endSeq: SessionSeq(unvalidated: 3)),
                  sources: [SessionSeq(unvalidated: 3)]),
        ]
        let closers = interruptedTurnClosers(events)
        let settled = closers.contains { event in
            if case .toolResult(let data) = event.data { return data.message.source.callId == "c1" }
            return false
        }
        #expect(settled)
    }
}

@Suite("评审修复:登记处")
struct SessionReviewStoreTests {
    @Test("创建播报被否决:条目删除、会话永久只读,并且发处置通知")
    func creationRollbackEmitsDisposed() throws {
        let store = SessionStore()
        let disposed = Trail()
        _ = store.addDisposalHandler { disposed.note($0.id) }
        _ = store.addCreationHandler { session in
            throw FlushFailure(id: 1)
        }
        #expect(throws: FlushFailure.self) { try store.create("s") }
        #expect(store.get("s") == nil)
        #expect(disposed.all == ["s"])
    }

    @Test("flush 核对的是实例:同 id 移除后重建,旧实例不能再 flush")
    func flushChecksInstanceIdentity() async throws {
        let store = SessionStore()
        let old = try store.create("same")
        store.remove("same")
        _ = try store.create("same")
        await #expect(throws: SessionError.self) { try await store.flush(old) }
    }

    @Test("多个 flush 处理器都失败时抛注册最早的那个,不管谁先失败")
    func flushThrowsFirstRegisteredFailure() async throws {
        let store = SessionStore()
        let session = try store.create("s")
        _ = store.addFlushHandler { _ in
            try await Task.sleep(for: .milliseconds(80))
            throw FlushFailure(id: 1)
        }
        _ = store.addFlushHandler { _ in
            throw FlushFailure(id: 2)
        }
        do {
            _ = try await store.flush(session)
            Issue.record("应当抛错")
        } catch let failure as FlushFailure {
            #expect(failure.id == 1)
        }
    }

    @Test("事件观察者登记得晚也收得到已活会话的事件;注销后两头都摘")
    func lateObserverSeesExistingSessions() throws {
        let store = SessionStore()
        let first = try store.create("first")
        try appendTurnStart(first, turn: 0)
        let seen = Trail()
        let registration = store.addEventObserver { _, event in seen.note("\(event.type)#\(event.seq.value)") }
        try appendTurnEnd(first, turn: 0)
        let second = try store.create("second")
        try appendTurnStart(second, turn: 0)
        #expect(seen.all == ["turn/end#1", "turn/start#0"])
        registration.cancel()
        try appendTurnStart(first, turn: 1)
        #expect(seen.all == ["turn/end#1", "turn/start#0"])
    }
}

@Suite("评审修复:投影登记处的报错口子")
struct SessionReviewProjectionDriveTests {
    /// 折到 turn/end 就抛错的投影。
    private struct Fragile: SessionProjectionDefinition {
        static var key: String { "fragile" }
        static var stateVersion: Int { 1 }
        struct State: Sendable, Codable, Equatable {
            var seen = 0
        }
        static func initialState(header: SessionHeader, inheritedEventCount: SessionLogOffset) -> State { State() }
        func apply(_ state: State, event: SessionEvent) throws -> State {
            if event.type == "turn/end" { throw FlushFailure(id: 7) }
            var next = state
            next.seen += 1
            return next
        }
    }

    @Test("热驱动抛错时报到口子上,不改变追加的结果;出错的格子留在原水位,读的时候如实抛")
    func driveErrorIsReportedAndReadsStillThrow() throws {
        let store = SessionStore()
        let registry = SessionProjectionRegistry(store: store)
        let handle = try registry.register(Fragile())
        let reported = Trail()
        registry.setDriveErrorHandler { _, event, error in reported.note("\(event.type):\(error)") }
        let session = try store.create("s")
        try appendTurnStart(session, turn: 0)
        try appendTurnEnd(session, turn: 0)
        // 事件照常入日志,错误报到口子上。
        #expect(session.seq.value == 2)
        #expect(reported.all.count == 1)
        #expect(reported.all.first?.hasPrefix("turn/end:") == true)
        // 读:补折到水位时同一个错抛给读的人。
        #expect(throws: FlushFailure.self) { _ = try handle.stateOf(session) }
        // 摘掉口子:之后的错只包含,不再报。
        registry.setDriveErrorHandler(nil)
        try appendTurnStart(session, turn: 1)
        #expect(reported.all.count == 1)
    }
}
