import Foundation
import Testing
@testable import SessionCore

// 切换甲(ADR-0033 第 11.3、11.4 节)给 SessionCore 补的词表:收尾原因的两种 Vela 自有种类、
// runtime-context 消息来源、轮界投影。线上形状必须与旧记录转换器原先借 unknown 写出来的
// 一字不差:转换出的文件与新循环写的文件是同一种文件,读侧只有一套。

/// 编一个可编码的值再解析成 JSONValue,给逐键比对的断言用。
private func encodedJSON<T: Encodable>(_ value: T) throws -> JSONValue {
    try #require(JSONValue.parse(String(decoding: JSONEncoder().encode(value), as: UTF8.self)))
}

/// 一条观察条目:runtime-context 来源的 user 消息。
private func observation(_ text: String, id: String, form: ContextForm? = nil,
                         sections: [ContextSnapshotSection]? = nil, summary: String? = nil) -> UserMessage {
    UserMessage(id: id,
                content: [ContentBlock.text(TextBlock(text: text))],
                source: .runtimeContext(RuntimeContextMessageSource(form: form, sections: sections, summary: summary)))
}

private func texts(_ messages: [SessionMessage]) -> [String] {
    messages.map { message in
        guard case .text(let block) = message.content.first else { return "" }
        return block.text
    }
}

@Suite("切换:收尾原因的两种自有种类", .timeLimit(.minutes(1)))
struct CutoverEndReasonTests {
    @Test("线上只有 kind 一个键,与转换器原先借 unknown 写出来的一字不差")
    func wireShapeMatchesUnknownEncoding() throws {
        for (typed, kind) in [(TurnEndReason.stepLimit, "step-limit"), (.stuck, "stuck")] {
            let viaCase = try encodedJSON(TurnEndData(turn: 3, reason: typed))
            let viaUnknown = try encodedJSON(TurnEndData(turn: 3, reason: .unknown(kind: kind, fields: .object(["kind": .string(kind)]))))
            #expect(viaCase == viaUnknown)
            #expect(viaCase == .object(["turn": .number(3), "reason": .object(["kind": .string(kind)])]))
        }
    }

    @Test("读回 {\"kind\":\"step-limit\"} 与 {\"kind\":\"stuck\"} 得到带类型的分支,不再是 unknown")
    func decodesToTypedCase() throws {
        let decoder = JSONDecoder()
        for (json, expected) in [
            (#"{"type":"turn/end","seq":2,"time":0,"data":{"turn":0,"reason":{"kind":"step-limit"}}}"#, TurnEndReason.stepLimit),
            (#"{"type":"turn/end","seq":2,"time":0,"data":{"turn":0,"reason":{"kind":"stuck"}}}"#, .stuck),
        ] {
            let event = try decoder.decode(SessionEvent.self, from: Data(json.utf8))
            guard case .turnEnd(let data) = event.data else { return #expect(Bool(false)) }
            #expect(data.reason == expected)
        }
    }

    @Test("追加与种子都收这两种收尾原因")
    func appendAndSeedAcceptBoth() throws {
        let session = try SessionLog(id: "s")
        try appendTurnStart(session, turn: 1)
        try session.append(.turnEnd(TurnEndData(turn: 1, reason: .stepLimit)))
        try appendTurnStart(session, turn: 2)
        try session.append(.turnEnd(TurnEndData(turn: 2, reason: .stuck)))
        // 做种子时这两种收尾原因同样被收下;分叉种子在末尾多一条 session/end-seed 标记。
        let seeded = try SessionLog(id: "s2", seed: session.snapshotEvents())
        #expect(Array(seeded.snapshotEvents().dropLast()) == session.snapshotEvents())
        #expect(seeded.snapshotEvents().last?.data == .sessionEndSeed(SessionEndSeedData(inherited: nil)))
    }
}

@Suite("切换:runtime-context 消息来源", .timeLimit(.minutes(1)))
struct CutoverRuntimeContextSourceTests {
    @Test("不声明形态时线上只有 kind,与转换器原先写出来的一字不差;读回得到带类型的分支")
    func undeclaredForm() throws {
        let message = observation("屏幕 A", id: "o1")
        #expect(try encodedJSON(message.source) == .object(["kind": .string("runtime-context")]))
        #expect(try encodedJSON(message.source)
            == (try encodedJSON(MessageSource.unknown(kind: "runtime-context", fields: .object(["kind": .string("runtime-context")])))))
        let back = try JSONDecoder().decode(UserMessage.self, from: JSONEncoder().encode(message))
        guard case .runtimeContext(let source) = back.source else { return #expect(Bool(false)) }
        #expect(source.form == nil && source.sections == nil && source.summary == nil)
        #expect(back == message)
    }

    @Test("本构建不认识的形态:整个来源原样留着放行,不拒绝这条事件;再写回去一字不差")
    func unknownFormPassesThrough() throws {
        let raw = #"{"id":"o9","role":"user","content":[{"type":"text","text":"屏幕 A"}],"source":{"kind":"runtime-context","form":"timeline","events":[1,2]}}"#
        let message = try JSONDecoder().decode(UserMessage.self, from: Data(raw.utf8))
        guard case .unknown(let kind, let fields) = message.source else { return #expect(Bool(false)) }
        #expect(kind == "runtime-context")
        let session = try SessionLog(id: "s")
        try session.append(.userMessage(message), surfaceOp: .append) // 不按不认识的形态校验字段
        let back = try JSONDecoder().decode(UserMessage.self, from: JSONEncoder().encode(message))
        #expect(back == message)
        #expect(try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(fields))
            == JSONValue.parse(#"{"kind":"runtime-context","form":"timeline","events":[1,2]}"#))
    }

    @Test("带形态的来源往返不丢字段")
    func formedSourceRoundTrip() throws {
        let message = observation("屏幕 A", id: "o1", form: .snapshot,
                                  sections: [ContextSnapshotSection(name: "screen", text: "A")])
        let back = try JSONDecoder().decode(UserMessage.self, from: JSONEncoder().encode(message))
        #expect(back == message)
        let notice = observation("上下文已重置", id: "n1", form: .notice, summary: "已清")
        let backNotice = try JSONDecoder().decode(UserMessage.self, from: JSONEncoder().encode(notice))
        #expect(backNotice == notice)
    }

    @Test("声明了 snapshot 必带 sections、notice 必带 summary、其余不带:追加时校验,被拒的不占序号")
    func formFieldsAreValidated() throws {
        let session = try SessionLog(id: "s")
        let section = ContextSnapshotSection(name: "screen", text: "A")
        try session.append(.userMessage(observation("A", id: "ok1", form: .snapshot, sections: [section])), surfaceOp: .append)
        try session.append(.userMessage(observation("已清", id: "ok2", form: .notice, summary: "重置")), surfaceOp: .append)
        try session.append(.userMessage(observation("目录", id: "ok3", form: .catalog)), surfaceOp: .append)
        try session.append(.userMessage(observation("没声明", id: "ok4")), surfaceOp: .append)
        for (label, message) in [
            ("snapshot 缺 sections", observation("x", id: "bad1", form: .snapshot)),
            ("notice 缺 summary", observation("x", id: "bad2", form: .notice)),
            ("notice 多带 sections", observation("x", id: "bad3", form: .notice, sections: [section], summary: "s")),
            ("catalog 多带 sections", observation("x", id: "bad4", form: .catalog, sections: [section])),
            ("没声明却带 summary", observation("x", id: "bad5", summary: "s")),
            ("snapshot 多带 summary", observation("x", id: "bad6", form: .snapshot, sections: [section], summary: "s")),
        ] {
            #expect(throws: SessionError.self, "\(label)") {
                try session.append(.userMessage(message), surfaceOp: .append)
            }
        }
        #expect(session.seq.value == 4)
    }

    @Test("新的一条观察用 surface 替换盖住前一条:派生历史里只有最新一份,日志里三份都在")
    func latestObservationOnly() throws {
        let session = try SessionLog(id: "s")
        _ = try session.append(.userMessage(makeUser("查一下屏幕", id: "u1")), surfaceOp: .append)
        let first = try session.append(.userMessage(observation("屏幕 A", id: "o1")), surfaceOp: .append)
        let second = try session.append(.userMessage(observation("屏幕 B", id: "o2")),
                                        surfaceOp: .replace(startSeq: first.seq, endSeq: first.seq),
                                        sourceEventSeqs: [first.seq])
        let third = try session.append(.userMessage(observation("屏幕 C", id: "o3")),
                                       surfaceOp: .replace(startSeq: second.seq, endSeq: second.seq),
                                       sourceEventSeqs: [second.seq])
        #expect(texts(try session.deriveMessages()) == ["查一下屏幕", "屏幕 C"])
        #expect(try session.deriveMessages().map(\.id) == ["u1", "o3"])
        #expect(session.snapshotEvents().map(\.seq.value) == [0, 1, 2, 3])
    }

    @Test("前一条观察已被检查点盖掉时不能再替换它:循环要退化成普通追加")
    func cannotReplaceCoveredObservation() throws {
        let session = try SessionLog(id: "s")
        _ = try session.append(.userMessage(makeUser("查一下屏幕", id: "u1")), surfaceOp: .append)
        let first = try session.append(.userMessage(observation("屏幕 A", id: "o1")), surfaceOp: .append)
        _ = try session.append(.userMessage(observation("回复", id: "a1")), surfaceOp: .append)
        // 压缩后的检查点把前两条盖成一条。
        let checkpoint = try session.append(.userMessage(makeUser("摘要", id: "k1")),
                                            surfaceOp: .replace(startSeq: SessionSeq(unvalidated: 0), endSeq: first.seq),
                                            sourceEventSeqs: [SessionSeq(unvalidated: 0), first.seq])
        #expect(throws: SessionError.self) {
            try session.append(.userMessage(observation("屏幕 C", id: "o3")),
                               surfaceOp: .replace(startSeq: first.seq, endSeq: first.seq),
                               sourceEventSeqs: [first.seq])
        }
        // 被拒的那条没占序号:下一个序号仍是检查点之后的那一个。
        #expect(session.seq.value == checkpoint.seq.value + 1)
        try session.append(.userMessage(observation("屏幕 C", id: "o3")), surfaceOp: .append)
        #expect(texts(try session.deriveMessages()) == ["摘要", "回复", "屏幕 C"])
    }
}

@Suite("切换:轮界投影", .timeLimit(.minutes(1)))
struct TurnBoundaryProjectionTests {
    private func event(_ seq: Int, _ data: SessionEventData) -> SessionEvent {
        SessionEvent(seq: SessionSeq(unvalidated: seq), time: 0, data: data)
    }

    @Test("初态:没有开着的轮、没有步的边界、lastTurn 为 0;键名与状态版本照 DSH")
    func initialStateAndIdentity() throws {
        let header = SessionHeader(version: SESSION_FORMAT_VERSION, id: "s", createdAt: 0, cwd: nil, isSeeded: false)
        #expect(TurnBoundaryProjection.key == "turnBoundary")
        #expect(TurnBoundaryProjection.stateVersion == 2)
        #expect(TurnBoundaryProjection.initialState(header: header, inheritedEventCount: SessionLogOffset(unvalidated: 0))
            == TurnBoundaryState())
    }

    @Test("折算逐条对照 projection.ts:35-54")
    func applyFollowsDSH() throws {
        let projection = TurnBoundaryProjection()
        let empty = TurnBoundaryState()
        let turnStart = event(4, .turnStart(TurnStartData(turn: 7)))
        let afterTurn = try projection.apply(empty, event: turnStart)
        #expect(afterTurn == TurnBoundaryState(openTurnStartSeq: 4, lastTurn: 7))
        let afterStepStart = try projection.apply(afterTurn, event: event(6, .stepStart(StepStartData(turn: 7, step: 0))))
        #expect(afterStepStart == TurnBoundaryState(openTurnStartSeq: 4, lastStepStartSeq: 6,
                                                    lastStepBoundary: StepBoundaryMark(kind: .start, seq: 6), lastTurn: 7))
        let afterStepEnd = try projection.apply(afterStepStart, event: event(9, .stepEnd(StepEndData(turn: 7, step: 0))))
        #expect(afterStepEnd.lastStepBoundary == StepBoundaryMark(kind: .end, seq: 9))
        #expect(afterStepEnd.lastStepStartSeq == 6)
        let afterTurnEnd = try projection.apply(afterStepEnd, event: event(10, .turnEnd(TurnEndData(turn: 7, reason: .completed))))
        #expect(afterTurnEnd == TurnBoundaryState(openTurnStartSeq: nil, lastStepStartSeq: 6,
                                                  lastStepBoundary: StepBoundaryMark(kind: .end, seq: 9), lastTurn: 7))
        // 别的事件原样返回传入的状态(同引用规矩):消息、收件口、不认识的收尾原因都不动它。
        for untouched in [
            event(11, .userMessage(makeUser("你好"))),
            event(12, .toolCall(ToolCallData(turn: 8, step: 0, callId: "c", name: "n", arguments: "{}")))
        ] {
            #expect(try projection.apply(afterTurnEnd, event: untouched) == afterTurnEnd)
        }
        let closedByUnknown = try projection.apply(
            afterStepEnd,
            event: event(10, .turnEnd(TurnEndData(turn: 7, reason: .unknown(kind: "future", fields: .object(["kind": .string("future")])))))
        )
        #expect(closedByUnknown.openTurnStartSeq == nil)
        // 崩溃恢复补的关轮、步数墙、原地打转同样清掉开着的轮。
        for reason in [TurnEndReason.interrupted, .stepLimit, .stuck, .aborted(reason: .user)] {
            let closed = try projection.apply(afterStepEnd, event: event(10, .turnEnd(TurnEndData(turn: 7, reason: reason))))
            #expect(closed.openTurnStartSeq == nil)
        }
    }

    @Test("登记后热驱动:追加完马上能读到,重启续轮号取 lastTurn + 1")
    func liveDrive() throws {
        let store = SessionStore()
        let registry = SessionProjectionRegistry(store: store)
        let handle = try registry.register(TurnBoundaryProjection())
        let session = try store.create("s")
        #expect(try handle.stateOf(session) == TurnBoundaryState())
        try appendTurnStart(session, turn: 1)
        #expect(try handle.stateOf(session).openTurnStartSeq == 0)
        try appendStepStart(session, turn: 1, step: 0)
        try appendStepEnd(session, turn: 1, step: 0)
        try appendTurnEnd(session, turn: 1)
        try appendTurnStart(session, turn: 2)
        let state = try handle.stateOf(session)
        #expect(state == TurnBoundaryState(openTurnStartSeq: 4, lastStepStartSeq: 1,
                                           lastStepBoundary: StepBoundaryMark(kind: .end, seq: 2), lastTurn: 2))
        #expect(state.lastTurn + 1 == 3)
        #expect(try registry.state(of: session, key: "turnBoundary")
            == .object(["openTurnStartSeq": .number(4), "lastStepStartSeq": .number(1),
                        "lastStepBoundary": .object(["kind": .string("end"), "seq": .number(2)]),
                        "lastTurn": .number(2)]))
    }

    @Test("晚登记从头折整段日志;检查点行 ver 2,拿它冷读与从头折得到同一个状态")
    func lateRegistrationAndCheckpointRoundTrip() throws {
        let store = SessionStore()
        let registry = SessionProjectionRegistry(store: store)
        let session = try store.create("s")
        try appendTurnStart(session, turn: 1)
        try appendStepStart(session, turn: 1, step: 0)
        try appendTurnEnd(session, turn: 1, reason: .stepLimit)
        try appendTurnStart(session, turn: 2)
        try appendStepStart(session, turn: 2, step: 0)
        let handle = try registry.register(TurnBoundaryProjection())
        let live = try handle.stateOf(session)
        let rows = try registry.checkpoint(session)
        #expect(rows["turnBoundary"]?.ver == 2)
        #expect(rows["turnBoundary"]?.seq == 4)
        let events = session.snapshotEvents()
        let fromScratch = try registry.restore([:], events: events, baseSeq: SessionLogOffset(unvalidated: 0),
                                               header: session.header, inheritedEventCount: session.inheritedEventCount)
        let fromRows = try registry.restore(rows, events: [], baseSeq: SessionLogOffset(unvalidated: 5),
                                            header: session.header, inheritedEventCount: session.inheritedEventCount)
        let expected: JSONValue = .object(["openTurnStartSeq": .number(3), "lastStepStartSeq": .number(4),
                                           "lastStepBoundary": .object(["kind": .string("start"), "seq": .number(4)]),
                                           "lastTurn": .number(2)])
        #expect(live == TurnBoundaryState(openTurnStartSeq: 3, lastStepStartSeq: 4,
                                          lastStepBoundary: StepBoundaryMark(kind: .start, seq: 4), lastTurn: 2))
        #expect(fromScratch.checkpoint["turnBoundary"]?.val == expected)
        #expect(fromRows.checkpoint["turnBoundary"]?.val == expected)
    }
}

@Suite("切换:任务卡步骤投影", .timeLimit(.minutes(1)))
struct TaskStepsProjectionTests {
    private let header = SessionHeader(version: SESSION_FORMAT_VERSION, id: "s", createdAt: 0, cwd: nil, isSeeded: false)
    private let projection = TaskStepsProjection()

    private func event(_ seq: Int, time: Int64, _ data: SessionEventData) -> SessionEvent {
        SessionEvent(seq: SessionSeq(unvalidated: seq), time: time, data: data)
    }

    private func reply(_ seq: Int, time: Int64 = 0, calls: [ToolCallBlock], usage: TokenUsage? = nil) -> SessionEvent {
        event(seq, time: time, .assistantMessage(AssistantMessageData(
            turn: 0, step: 0, message: makeAssistant("", calls: calls, id: "a\(seq)"), stream: [], usage: usage)))
    }

    private func call(_ seq: Int, time: Int64, id: String) -> SessionEvent {
        event(seq, time: time, .toolCall(ToolCallData(turn: 0, step: 0, callId: id, name: "tool-\(id)", arguments: "{}")))
    }

    private func result(_ seq: Int, time: Int64, id: String, _ text: String, isError: Bool = false) -> SessionEvent {
        event(seq, time: time, .toolResult(ToolResultData(turn: 0, step: 0, message: makeToolResult(id, text, isError: isError))))
    }

    @Test("每次执行过的调用一行:工具名、一句话结果、调用 id、序号与时刻、耗时、那一步的用量")
    func foldsOneRowPerCall() throws {
        let usage = TokenUsage(inputTokens: 100, outputTokens: 20, cacheReadTokens: 7)
        var state = TaskStepsProjection.initialState(header: header, inheritedEventCount: SessionLogOffset(unvalidated: 0))
        state = try projection.apply(state, event: reply(3, calls: [ToolCallBlock(id: "c1", name: "read_file", arguments: "{}")], usage: usage))
        state = try projection.apply(state, event: call(4, time: 1_050, id: "c1"))
        state = try projection.apply(state, event: result(6, time: 1_400, id: "c1", "第一行\n第二行"))
        #expect(projection.view(state) == [
            TaskStepRow(callId: "c1", tool: "tool-c1", note: "第一行", failed: false, seq: 6, at: 1_400,
                        durationMilliseconds: 350, usage: usage),
        ])
        #expect(TaskStepsProjection.key == "task-steps")
        #expect(TaskStepsProjection.stateVersion == 1)
    }

    @Test("一句话结果照旧规矩:取第一行,超过 80 个字符截断加省略号,失败的加「失败:」,没有文本是空串")
    func noteFollowsOldRule() throws {
        let long = String(repeating: "长", count: 90)
        var state = TaskStepsProjection.initialState(header: header, inheritedEventCount: SessionLogOffset(unvalidated: 0))
        for (index, text) in ["  缩进的第一行 \n 后面还有", long, "读不到文件", ""].enumerated() {
            state = try projection.apply(state, event: result(0, time: 5, id: "c\(index)", text, isError: index == 2))
        }
        let rows = projection.view(state)
        #expect(rows.map(\.note) == ["  缩进的第一行 ", String(long.prefix(80)) + "…", "失败:读不到文件", ""])
        #expect(rows.map(\.failed) == [false, false, true, false])
        // 结果之前没记到调用:工具名空、没有耗时与用量;照样成一行。
        #expect(rows.allSatisfy { $0.tool == "" && $0.durationMilliseconds == nil && $0.usage == nil })
    }

    @Test("一条回复带出多个调用:各带这条回复的用量;下一条回复换掉用量表,没报用量的回复不带")
    func usageFollowsTheReplyThatIssuedTheCall() throws {
        let first = TokenUsage(inputTokens: 10, outputTokens: 1)
        var state = TaskStepsProjection.initialState(header: header, inheritedEventCount: SessionLogOffset(unvalidated: 0))
        state = try projection.apply(state, event: reply(0, calls: [
            ToolCallBlock(id: "c1", name: "a", arguments: "{}"), ToolCallBlock(id: "c2", name: "b", arguments: "{}"),
        ], usage: first))
        // 一条回复的调用在下一条回复之前全部结算(模型的下一条回复要等工具结果)。
        state = try projection.apply(state, event: call(1, time: 10, id: "c1"))
        state = try projection.apply(state, event: result(2, time: 20, id: "c1", "x"))
        state = try projection.apply(state, event: call(3, time: 30, id: "c2"))
        state = try projection.apply(state, event: result(4, time: 40, id: "c2", "y"))
        state = try projection.apply(state, event: reply(5, calls: [ToolCallBlock(id: "c3", name: "c", arguments: "{}")]))
        state = try projection.apply(state, event: call(6, time: 50, id: "c3"))
        state = try projection.apply(state, event: result(7, time: 60, id: "c3", "z"))
        let rows = projection.view(state)
        #expect(rows.map(\.callId) == ["c1", "c2", "c3"])
        #expect(rows.map(\.usage) == [first, first, nil])
        // 结算完的调用从待答表里清掉。
        #expect(state.openCalls.isEmpty)
    }

    @Test("结果事后被改写内容:更新原来那一行,不另起一行")
    func rewrittenResultUpdatesItsRow() throws {
        var state = TaskStepsProjection.initialState(header: header, inheritedEventCount: SessionLogOffset(unvalidated: 0))
        state = try projection.apply(state, event: call(0, time: 0, id: "c1"))
        state = try projection.apply(state, event: result(1, time: 9, id: "c1", "先是这样"))
        state = try projection.apply(state, event: result(2, time: 12, id: "c1", "后来改写", isError: true))
        #expect(projection.view(state) == [
            // 耗时照旧记第一次结算时的(从调用到原结果)。
            TaskStepRow(callId: "c1", tool: "tool-c1", note: "失败:后来改写", failed: true, seq: 2, at: 12,
                        durationMilliseconds: 9, usage: nil),
        ])
    }

    @Test("不关心的事件原样返回传入的状态;登记后热驱动,视图与检查点行跟着走")
    func untouchedEventsAndLiveDrive() throws {
        var state = TaskStepsProjection.initialState(header: header, inheritedEventCount: SessionLogOffset(unvalidated: 0))
        state = try projection.apply(state, event: call(0, time: 0, id: "c1"))
        for unrelated in [event(1, time: 0, .turnStart(TurnStartData(turn: 0))), event(2, time: 0, .userMessage(makeUser("你好")))] {
            #expect(try projection.apply(state, event: unrelated) == state)
        }
        let store = SessionStore()
        let registry = SessionProjectionRegistry(store: store)
        let handle = try registry.register(TaskStepsProjection())
        let session = try store.create("s")
        try appendTurnStart(session, turn: 0)
        try appendAssistant(session, turn: 0, step: 0, text: "", calls: [ToolCallBlock(id: "c1", name: "read_file", arguments: "{}")])
        try session.append(.toolCall(ToolCallData(turn: 0, step: 0, callId: "c1", name: "read_file", arguments: "{}")))
        try session.append(.toolResult(ToolResultData(turn: 0, step: 0, message: makeToolResult("c1", "结果"))), surfaceOp: .append)
        #expect(try handle.stateOf(session).steps.map(\.note) == ["结果"])
        #expect(try registry.checkpoint(session)["task-steps"]?.seq == 3)
        // 视图就是行数组本身,线上形状逐键可解回 TaskStepRow;时刻是真实追加时刻,只断言有值。
        let view = try #require(try registry.snapshot(session).values["task-steps"])
        let decoded = try JSONDecoder().decode([TaskStepRow].self, from: JSONEncoder().encode(view))
        #expect(decoded.count == 1)
        #expect(decoded.first?.tool == "read_file")
        #expect(decoded.first?.note == "结果")
        #expect(decoded.first?.callId == "c1")
        #expect(decoded.first?.seq == 3)
        #expect((decoded.first?.at ?? 0) > 0)
        #expect(decoded.first?.durationMilliseconds != nil)
    }
}

@Suite("切换:用量投影", .timeLimit(.minutes(1)))
struct UsageProjectionTests {
    private let header = SessionHeader(version: SESSION_FORMAT_VERSION, id: "s", createdAt: 0, cwd: nil, isSeeded: false)
    private let projection = UsageProjection()

    private func reply(_ seq: Int, _ usage: TokenUsage?) -> SessionEvent {
        SessionEvent(seq: SessionSeq(unvalidated: seq), time: 0, data: .assistantMessage(AssistantMessageData(
            turn: 0, step: 0, message: makeAssistant("回复", id: "a\(seq)"), stream: [], usage: usage)))
    }

    @Test("最近一条取最新的回复;累计把各条相加")
    func latestAndRunningTotal() throws {
        var state = UsageProjection.initialState(header: header, inheritedEventCount: SessionLogOffset(unvalidated: 0))
        #expect(projection.view(state) == UsageView(latest: nil, total: TokenUsage(inputTokens: 0, outputTokens: 0)))
        state = try projection.apply(
            state,
            event: reply(0, TokenUsage(inputTokens: 10, outputTokens: 2, totalTokens: 12, cacheReadTokens: 4, reasoningTokens: 1))
        )
        state = try projection.apply(
            state,
            event: reply(1, TokenUsage(inputTokens: 20, outputTokens: 3, totalTokens: 23, cacheReadTokens: 6, reasoningTokens: 2))
        )
        #expect(projection.view(state) == UsageView(
            latest: TokenUsage(inputTokens: 20, outputTokens: 3, totalTokens: 23, cacheReadTokens: 6, reasoningTokens: 2),
            total: TokenUsage(inputTokens: 30, outputTokens: 5, totalTokens: 35, cacheReadTokens: 10, cacheWriteTokens: nil, reasoningTokens: 3)))
        #expect(UsageProjection.key == "usage")
        #expect(UsageProjection.stateVersion == 1)
    }

    @Test("可选项只在每条回复都报了的时候才有:有一条没报,这一项的合计就是 nil")
    func optionalFieldsNeedEveryReply() throws {
        var state = UsageProjection.initialState(header: header, inheritedEventCount: SessionLogOffset(unvalidated: 0))
        state = try projection.apply(state, event: reply(0, TokenUsage(inputTokens: 10, outputTokens: 2, cacheReadTokens: 4)))
        state = try projection.apply(state, event: reply(1, TokenUsage(inputTokens: 20, outputTokens: 3)))
        #expect(projection.view(state).total == TokenUsage(inputTokens: 30, outputTokens: 5, cacheReadTokens: nil))
    }

    @Test("没报用量的回复、别的回复与压缩事件都不改动状态:被盖掉的回复照样算在累计里")
    func untouchedEvents() throws {
        var state = UsageProjection.initialState(header: header, inheritedEventCount: SessionLogOffset(unvalidated: 0))
        state = try projection.apply(state, event: reply(0, TokenUsage(inputTokens: 10, outputTokens: 2)))
        for unrelated in [
            reply(1, nil),
            SessionEvent(seq: SessionSeq(unvalidated: 2), time: 0, data: .compactionStart(CompactionStartData(compactionId: "c1"))),
            SessionEvent(seq: SessionSeq(unvalidated: 3), time: 0, data: .userMessage(makeUser("你好"))),
            SessionEvent(seq: SessionSeq(unvalidated: 4), time: 0, data: .assistantAttempt(AssistantAttemptData(turn: 0, step: 0, stream: []))),
        ] {
            #expect(try projection.apply(state, event: unrelated) == state)
        }
    }

    @Test("登记后热驱动:视图进快照,检查点行记到日志尾")
    func liveDrive() throws {
        let store = SessionStore()
        let registry = SessionProjectionRegistry(store: store)
        let handle = try registry.register(UsageProjection())
        let session = try store.create("s")
        try appendTurnStart(session, turn: 0)
        try appendAssistant(session, turn: 0, step: 0, text: "回复")
        try appendTurnEnd(session, turn: 0)
        try appendTurnStart(session, turn: 1)
        try appendStepStart(session, turn: 1, step: 0)
        try session.append(.assistantMessage(AssistantMessageData(
            turn: 1, step: 0, message: makeAssistant("又回复", id: "a2"), stream: [],
            usage: TokenUsage(inputTokens: 7, outputTokens: 1))), surfaceOp: .append)
        #expect(try handle.stateOf(session).inputTokens == 7)
        let snapshot = try registry.snapshot(session)
        #expect(snapshot.values["usage"] == .object([
            "latest": .object(["inputTokens": .number(7), "outputTokens": .number(1)]),
            "total": .object(["inputTokens": .number(7), "outputTokens": .number(1)]),
        ]))
        #expect(try registry.checkpoint(session)["usage"]?.seq == 5)
    }
}
