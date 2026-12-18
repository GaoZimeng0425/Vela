import Foundation
import Testing
@testable import SessionCore

// JSON 线上形状:每条事件一行 {"type","seq","time","data","ignorable"?,"surfaceOp"?,"sourceEventSeqs"?},
// 字段名与 DSH 逐字相同。用几条按 DSH 形状手写的 JSON 字面量钉住读侧;
// 写侧用「编码后再解回来」与逐键检查钉住。

@Suite("事件编解码", .timeLimit(.minutes(1)))
struct SessionEventJSONTests {
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    private func roundTrip(_ data: SessionEventData) throws -> SessionEventData {
        let event = SessionEvent(seq: SessionSeq(unvalidated: 7), time: 1_700_000_000_000, data: data)
        let encoded = try encoder.encode(event)
        let decoded = try decoder.decode(SessionEvent.self, from: encoded)
        #expect(decoded == event)
        #expect(decoded.type == data.type)
        return decoded.data
    }

    @Test("每种核心词表事件的载荷编解码往返")
    func roundTripEveryPayload() throws {
        // turn/step 四种。
        #expect(try roundTrip(.turnStart(TurnStartData(turn: 2))) == .turnStart(TurnStartData(turn: 2)))
        #expect(try roundTrip(.stepEnd(StepEndData(turn: 2, step: 1))) == .stepEnd(StepEndData(turn: 2, step: 1)))
        // user/message:载荷就是消息本身。
        #expect(try roundTrip(.userMessage(makeUser("你好"))) == .userMessage(makeUser("你好")))
        // developer/message:带 headerSeq。
        let developer = DeveloperMessageData(
            turn: 0, step: 1,
            message: DeveloperMessage(id: "d", content: [ContentBlock.toolAddition(ToolAdditionBlock(toolName: "t"))], source: .user),
            headerSeq: try SessionSeq(1))
        #expect(try roundTrip(.developerMessage(developer)) == .developerMessage(developer))
        // system/message。
        let system = SystemMessageData(turn: 0, step: 0, message: makeSystem("系统"))
        #expect(try roundTrip(.systemMessage(system)) == .systemMessage(system))
        // assistant/message:流、用量、interrupted。
        let assistant = AssistantMessageData(
            turn: 0, step: 0, message: makeAssistant("回复"),
            stream: [
                .textChunks(AssistantTextChunkRun(time0: 1, index: 0, dt: [2, 3], texts: ["x", "y"])),
                .toolCallChunks(AssistantToolCallChunkRun(time0: 4, index: 1, dt: [5], id: "c", name: "read", args: ["{}"])),
                .chunk(time: 6, chunk: .object(["type": .string("usage")])),
            ],
            usage: TokenUsage(inputTokens: 5, outputTokens: 6, cacheReadTokens: 7, reasoningTokens: 8),
            interrupted: true)
        #expect(try roundTrip(.assistantMessage(assistant)) == .assistantMessage(assistant))
        // assistant/attempt。
        let attempt = AssistantAttemptData(turn: 0, step: 0, stream: assistant.stream)
        #expect(try roundTrip(.assistantAttempt(attempt)) == .assistantAttempt(attempt))
        // tool/call 与 tool/result(带 error 与 meta)。
        let call = ToolCallData(turn: 0, step: 0, callId: "c1", name: "read", arguments: #"{"x":1}"#)
        #expect(try roundTrip(.toolCall(call)) == .toolCall(call))
        let result = ToolResultData(
            turn: 0, step: 0, message: makeToolResult("c1", "结果", isError: true),
            error: ToolResultError(name: "N", code: "C", reason: "原因"),
            meta: .object(["k": .number(1)]))
        #expect(try roundTrip(.toolResult(result)) == .toolResult(result))
        // request/header 与 request/context。
        let header = RequestHeaderData(header: makeHeader(tools: [makeToolSchema("t")]), reason: .change, startsSeries: true)
        #expect(try roundTrip(.requestHeader(header)) == .requestHeader(header))
        let context = RequestContext(provider: "p", model: "m", contextWindow: 10, systemPromptUpdate: .inHistory)
        #expect(try roundTrip(.requestContext(context)) == .requestContext(context))
        // 收件口。
        let splice = InboxSplice(target: .nextStep, start: 1, removedCount: 2,
                                 inserted: [makeUser("排队", id: "u2")], outcome: .canceled)
        #expect(try roundTrip(.agentInboxSpliced(splice)) == .agentInboxSpliced(splice))
        // 压缩三种。
        let start = CompactionStartData(compactionId: "cp", sourceCommandId: "cmd", turn: 4)
        #expect(try roundTrip(.compactionStart(start)) == .compactionStart(start))
        let summary = CompactionSummaryData(
            compactionId: "cp", summary: [ContentBlock.text(TextBlock(text: "摘要"))],
            shadowedRange: ShadowedRange(start: try SessionSeq(2), end: try SessionSeq(5)),
            shadowedSeqs: [try SessionSeq(2), try SessionSeq(5)],
            shadowedTokenCount: 10, provider: "p", model: "m",
            maxTokens: 100, usage: TokenUsage(inputTokens: 1, outputTokens: 2),
            rawOutput: [ContentBlock.text(TextBlock(text: "原始"))], llmStreamCall: true)
        #expect(try roundTrip(.compactionSummary(summary)) == .compactionSummary(summary))
        let end = CompactionEndData(compactionId: "cp", turn: nil, error: "失败原因")
        #expect(try roundTrip(.compactionEnd(end)) == .compactionEnd(end))
        // 开放口子。
        let record = PluginRecord(type: "vela/gate/decided", data: .object(["ok": .bool(true)]))
        #expect(try roundTrip(.plugin(record)) == .plugin(record))
    }

    @Test("seq 相关字段在线上都是裸数字:信封 seq、headerSeq、sourceEventSeqs、shadowedRange")
    func seqFieldsAreBareNumbers() throws {
        let developer = SessionEvent(
            seq: SessionSeq(unvalidated: 9), time: 1,
            data: .developerMessage(DeveloperMessageData(
                turn: 0, step: 0,
                message: DeveloperMessage(id: "d", content: [], source: .user),
                headerSeq: try SessionSeq(2))))
        let object = try JSONSerialization.jsonObject(with: encoder.encode(developer)) as? [String: Any]
        #expect(object?["seq"] as? Int == 9)
        #expect((object?["data"] as? [String: Any])?["headerSeq"] as? Int == 2)

        let summary = SessionEvent(
            seq: SessionSeq(unvalidated: 5), time: 1,
            data: .compactionSummary(CompactionSummaryData(
                compactionId: "cp", summary: [],
                shadowedRange: ShadowedRange(start: SessionSeq(unvalidated: 1), end: SessionSeq(unvalidated: 4)),
                shadowedSeqs: [SessionSeq(unvalidated: 1), SessionSeq(unvalidated: 4)],
                shadowedTokenCount: 0, provider: "p", model: "m")))
        let summaryObject = try JSONSerialization.jsonObject(with: encoder.encode(summary)) as? [String: Any]
        let payload = summaryObject?["data"] as? [String: Any]
        let range = payload?["shadowedRange"] as? [String: Any]
        #expect(range?["start"] as? Int == 1)
        #expect(range?["end"] as? Int == 4)
        #expect((payload?["shadowedSeqs"] as? [Int]) == [1, 4])
    }

    @Test("七种收尾原因编解码往返,含取消原因")
    func turnEndReasonRoundTrip() throws {
        let reasons: [TurnEndReason] = [
            .completed,
            .aborted(reason: .user),
            .aborted(reason: .parent),
            .aborted(reason: .hook(reason: "钩子说的")),
            .aborted(reason: .disposed),
            .aborted(reason: .legacy),
            .blocked,
            .error(LlmFailure(message: "连接断开", code: "ECONNRESET", status: 502, providerRetryAfterMs: 1200, requestId: "req-1")),
            .maxTokens,
            .interrupted,
            .forked,
        ]
        for reason in reasons {
            let data = SessionEventData.turnEnd(TurnEndData(turn: 0, reason: reason))
            #expect(try roundTrip(data) == data)
        }
    }

    @Test("手写的 DSH 形状 JSON:user/message 带 surfaceOp append")
    func decodeHandwrittenUserMessage() throws {
        let json = #"{"type":"user/message","seq":3,"time":1700000000000,"data":{"id":"u1","role":"user","content":[{"type":"text","text":"你好"}],"source":{"kind":"user"}},"surfaceOp":"append"}"#
        let event = try decoder.decode(SessionEvent.self, from: Data(json.utf8))
        #expect(event.type == "user/message")
        #expect(event.seq.value == 3)
        #expect(event.time == 1_700_000_000_000)
        #expect(event.ignorable == nil)
        #expect(event.surfaceOp == .append)
        #expect(event.sourceEventSeqs == nil)
        #expect(event.type == "user/message")
        guard case .userMessage(let message) = event.data else { return }
        #expect(message.id == "u1")
        #expect(message.role == "user")
        // 编码回去:顶层键齐全,缺省的可选键不写。
        let object = try JSONSerialization.jsonObject(with: encoder.encode(event)) as? [String: Any]
        #expect(object?["type"] as? String == "user/message")
        #expect(object?["seq"] as? Int == 3)
        #expect(object?["surfaceOp"] as? String == "append")
        #expect(object?.keys.contains("ignorable") != true)
        #expect(object?.keys.contains("sourceEventSeqs") != true)
    }

    @Test("手写的 DSH 形状 JSON:tool/result 带 error、meta、sourceEventSeqs 与 replace 标记")
    func decodeHandwrittenToolResultReplace() throws {
        let json = """
        {"type":"tool/result","seq":6,"time":1700000000001,
         "data":{"turn":0,"step":0,"message":{"id":"t1","role":"tool","content":[{"type":"text","text":"新内容"}],"source":{"kind":"tool","callId":"c1"},"toolCallId":"c1"},"error":{"name":"N","code":"C"}},"surfaceOp":{"op":"replace","startSeq":6,"endSeq":6},"sourceEventSeqs":[6]}
        """
        let event = try decoder.decode(SessionEvent.self, from: Data(json.utf8))
        #expect(event.surfaceOp == .replace(startSeq: SessionSeq(unvalidated: 6), endSeq: SessionSeq(unvalidated: 6)))
        #expect(event.sourceEventSeqs == [SessionSeq(unvalidated: 6)])
        #expect(event.type == "tool/result")
        guard case .toolResult(let data) = event.data else { return }
        #expect(data.error?.code == "C")
        #expect(data.error?.reason == nil)
        #expect(data.meta == nil)
    }

    @Test("手写的 DSH 形状 JSON:compaction/start 的 turn 是显式 null,编码回去键还在")
    func compactionTurnNullStaysExplicit() throws {
        let json = #"{"type":"compaction/start","seq":1,"time":1700000000002,"data":{"compactionId":"cp","turn":null}}"#
        let event = try decoder.decode(SessionEvent.self, from: Data(json.utf8))
        #expect(event.type == "compaction/start")
        guard case .compactionStart(let data) = event.data else { return }
        #expect(data.turn == nil)
        #expect(data.sourceCommandId == nil)
        let object = try JSONSerialization.jsonObject(with: encoder.encode(event)) as? [String: Any]
        let payload = object?["data"] as? [String: Any]
        // DSH 的 turn: number|null 在线上是显式 null;省略与 null 不是同一种形状。
        #expect(payload?.keys.contains("turn") == true)
        #expect(payload?["turn"] is NSNull)
    }

    @Test("手写的 DSH 形状 JSON:agent/inbox/spliced 的缺省可选键")
    func decodeHandwrittenInboxSplice() throws {
        let json = #"{"type":"agent/inbox/spliced","seq":2,"time":1700000000003,"data":{"target":"next-turn","start":0,"inserted":[]}}"#
        let event = try decoder.decode(SessionEvent.self, from: Data(json.utf8))
        #expect(event.type == "agent/inbox/spliced")
        guard case .agentInboxSpliced(let splice) = event.data else { return }
        #expect(splice.target == .nextTurn)
        #expect(splice.removedCount == nil)
        #expect(splice.outcome == nil)
        #expect(splice.inserted.isEmpty)
    }

    @Test("不认识但 ignorable 的类型解成 plugin,保 seq 连续;编码回去带 ignorable:true")
    func unknownIgnorableBecomesPlugin() throws {
        let json = #"{"type":"vela/future","seq":4,"time":1700000000004,"data":{"x":1},"ignorable":true}"#
        let event = try decoder.decode(SessionEvent.self, from: Data(json.utf8))
        #expect(event.type == "vela/future")
        guard case .plugin(let record) = event.data else { return }
        #expect(record.type == "vela/future")
        #expect(record.data == .object(["x": .number(1)]))
        #expect(event.ignorable == true)
        let object = try JSONSerialization.jsonObject(with: encoder.encode(event)) as? [String: Any]
        #expect(object?["type"] as? String == "vela/future")
        #expect(object?["ignorable"] as? Bool == true)
    }

    @Test("不认识的消息来源种类照 DSH 放行:整个来源对象原样留住,往返不丢")
    func unknownMessageSourceKept() throws {
        let json = #"{"type":"user/message","seq":0,"time":1700000000000,"data":{"id":"u1","role":"user","content":[{"type":"text","text":"你好"}],"source":{"kind":"event","origin":"task/42"}},"surfaceOp":"append"}"#
        let event = try decoder.decode(SessionEvent.self, from: Data(json.utf8))
        guard case .userMessage(let message) = event.data, case .unknown(let kind, let fields) = message.source else { return }
        #expect(kind == "event")
        #expect(fields == .object(["kind": .string("event"), "origin": .string("task/42")]))
        let again = try decoder.decode(SessionEvent.self, from: try encoder.encode(event))
        #expect(again == event)
    }

    @Test("不认识的收尾原因照 DSH 可扩展的表放行:kind 与全部字段原样往返")
    func unknownTurnEndReasonKept() throws {
        let json = #"{"type":"turn/end","seq":1,"time":1700000000001,"data":{"turn":0,"reason":{"kind":"max-steps","limit":30}}}"#
        let event = try decoder.decode(SessionEvent.self, from: Data(json.utf8))
        guard case .turnEnd(let data) = event.data, case .unknown(let kind, let fields) = data.reason else { return }
        #expect(kind == "max-steps")
        #expect(fields == .object(["kind": .string("max-steps"), "limit": .number(30)]))
        let again = try decoder.decode(SessionEvent.self, from: try encoder.encode(event))
        #expect(again == event)
    }

    @Test("不认识又没标 ignorable 的类型拒绝重建;ignorable:false 也拒绝")
    func unknownRequiredRefused() throws {
        let json = #"{"type":"someone/new","seq":5,"time":1700000000005,"data":{}}"#
        #expect(throws: SessionError.self) {
            try decoder.decode(SessionEvent.self, from: Data(json.utf8))
        }
        let badMarker = #"{"type":"someone/new","seq":5,"time":1700000000005,"data":{},"ignorable":false}"#
        #expect(throws: DecodingError.self) {
            try decoder.decode(SessionEvent.self, from: Data(badMarker.utf8))
        }
    }

    @Test("信封字段非法:seq 负数、缺 data、surfaceOp 形状不对都拒绝")
    func envelopeRejectsBadShapes() throws {
        #expect(throws: DecodingError.self) {
            try decoder.decode(SessionEvent.self, from: Data(#"{"type":"turn/start","seq":-1,"time":0,"data":{"turn":0}}"#.utf8))
        }
        #expect(throws: DecodingError.self) {
            try decoder.decode(SessionEvent.self, from: Data(#"{"type":"turn/start","seq":0,"time":0}"#.utf8))
        }
        #expect(throws: SessionError.self) {
            try decoder.decode(SessionEvent.self, from: Data(#"{"type":"user/message","seq":0,"time":0,"data":{"id":"u","role":"user","content":[],"source":{"kind":"user"}},"surfaceOp":{"op":"replace","startSeq":0}}"#.utf8))
        }
        #expect(throws: SessionError.self) {
            try decoder.decode(SessionEvent.self, from: Data(#"{"type":"user/message","seq":0,"time":0,"data":{"id":"u","role":"user","content":[],"source":{"kind":"user"}},"surfaceOp":"prepend"}"#.utf8))
        }
    }

    @Test("ignorable 缺省与 surface 元数据的组合在往返里保持")
    func envelopeMetadataRoundTrip() throws {
        let event = SessionEvent(
            seq: SessionSeq(unvalidated: 3),
            time: 1_700_000_000_006,
            data: .sessionEndSeed(SessionEndSeedData(inherited: nil)),
            ignorable: nil,
            surfaceOp: nil,
            sourceEventSeqs: nil)
        let decoded = try decoder.decode(SessionEvent.self, from: try encoder.encode(event))
        #expect(decoded == event)
        let marked = SessionEvent(
            seq: SessionSeq(unvalidated: 4),
            time: 1_700_000_000_007,
            data: .plugin(PluginRecord(type: "vela/note", data: .null)),
            ignorable: true)
        let decodedMarked = try decoder.decode(SessionEvent.self, from: try encoder.encode(marked))
        #expect(decodedMarked == marked)
        #expect(decodedMarked.data == .plugin(PluginRecord(type: "vela/note", data: .null)))
    }
}
