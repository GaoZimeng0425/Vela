import Foundation
import Testing
@testable import SessionCore

// surface 合同与派生历史:对照 DSH core/session/src/surface.ts。
// 每条拒绝一个测试;派生历史测空内容、原位插入、代数、增量与从头折的一致。

@Suite("surface 合同", .timeLimit(.minutes(1)))
struct SessionSurfaceContractTests {
    /// 开头带系统提示词与一条用户消息的日志,返回(日志, 系统事件, 用户事件)。
    private func makeLogWithSystemAndUser() throws -> (SessionLog, SessionEvent, SessionEvent) {
        let log = try SessionLog(id: "s")
        try appendTurnStart(log, turn: 0)
        let system = try appendSystem(log, turn: 0, step: 0, text: "系统提示词")
        let user = try appendUser(log, text: "第一版")
        return (log, system, user)
    }

    @Test("非 surface 类型不许带 surfaceOp 或 sourceEventSeqs;surface 类型必须带 surfaceOp")
    func surfaceMarkerEligibility() throws {
        let log = try SessionLog(id: "s")
        try appendTurnStart(log, turn: 0)
        // turn/start 带了 append:拒。
        #expect(throws: SessionError.self) {
            try log.append(.turnStart(TurnStartData(turn: 1)), surfaceOp: .append)
        }
        #expect(throws: SessionError.self) {
            try log.append(.toolCall(ToolCallData(turn: 0, step: 0, callId: "c", name: "t", arguments: "{}")),
                           sourceEventSeqs: [try SessionSeq(0)])
        }
        // user/message 不带 surfaceOp:拒。
        #expect(throws: SessionError.self) {
            try log.append(.userMessage(makeUser("没标记")))
        }
    }

    @Test("替换区间两端都必须是当前 surface 节点;start 在 end 之后被拒")
    func replaceRangeRules() throws {
        let (log, system, user) = try makeLogWithSystemAndUser()
        // start 不是 surface 节点。
        #expect(throws: SessionError.self) {
            try log.append(.userMessage(makeUser("替换", id: "r1")),
                           surfaceOp: .replace(startSeq: try SessionSeq(99), endSeq: user.seq),
                           sourceEventSeqs: [user.seq])
        }
        // end 不是 surface 节点。
        #expect(throws: SessionError.self) {
            try log.append(.userMessage(makeUser("替换", id: "r2")),
                           surfaceOp: .replace(startSeq: user.seq, endSeq: try SessionSeq(99)),
                           sourceEventSeqs: [user.seq])
        }
        // 两端都存在但顺序反了:system 节点在 user 节点之后。
        #expect(throws: SessionError.self) {
            try log.append(.userMessage(makeUser("替换", id: "r3")),
                           surfaceOp: .replace(startSeq: user.seq, endSeq: system.seq),
                           sourceEventSeqs: [system.seq, user.seq])
        }
        // 合法替换:单节点,原位插入。
        let replacement = try log.append(.userMessage(makeUser("第二版", id: "r4")),
                                         surfaceOp: .replace(startSeq: user.seq, endSeq: user.seq),
                                         sourceEventSeqs: [user.seq])
        let snapshot = try log.surface()
        #expect(snapshot.nodes == [system.seq, replacement.seq])
    }

    @Test("替换区间的两端必须早于新事件")
    func replaceBoundsMustBeEarlier() throws {
        let (log, _, user) = try makeLogWithSystemAndUser()
        // endSeq 不早于当前事件(它自己的 seq 还没分配,用当前 seq 模拟越界)。
        let nextSeq = try SessionSeq(log.seq.value)
        #expect(throws: SessionError.self) {
            try log.append(.userMessage(makeUser("替换", id: "r1")),
                           surfaceOp: .replace(startSeq: user.seq, endSeq: nextSeq),
                           sourceEventSeqs: [user.seq])
        }
        #expect(throws: SessionError.self) {
            try log.append(.userMessage(makeUser("替换", id: "r2")),
                           surfaceOp: .replace(startSeq: nextSeq, endSeq: nextSeq),
                           sourceEventSeqs: [])
        }
    }

    @Test("sourceEventSeqs 的四种违规:空、重复、不早于当前、替换时缺被遮蔽节点")
    func sourceEventSeqsViolations() throws {
        let (log, system, user) = try makeLogWithSystemAndUser()

        // 空:拒。
        #expect(throws: SessionError.self) {
            try log.append(.userMessage(makeUser("v", id: "v1")),
                           surfaceOp: .append, sourceEventSeqs: [])
        }
        // 重复:拒。
        #expect(throws: SessionError.self) {
            try log.append(.userMessage(makeUser("v", id: "v2")),
                           surfaceOp: .append, sourceEventSeqs: [system.seq, system.seq])
        }
        // 不早于当前:拒(seq >= 当前事件序号)。
        #expect(throws: SessionError.self) {
            try log.append(.userMessage(makeUser("v", id: "v3")),
                           surfaceOp: .append, sourceEventSeqs: [SessionSeq(unvalidated: log.seq.value)])
        }
        // 替换时缺被遮蔽节点:只引了 system,没引 user。
        #expect(throws: SessionError.self) {
            try log.append(.userMessage(makeUser("v", id: "v4")),
                           surfaceOp: .replace(startSeq: system.seq, endSeq: user.seq),
                           sourceEventSeqs: [system.seq])
        }
    }

    @Test("assistant/message 禁带 sourceEventSeqs")
    func assistantMessageForbiddenSourceSeqs() throws {
        let (log, _, _) = try makeLogWithSystemAndUser()
        #expect(throws: SessionError.self) {
            try log.append(.assistantMessage(AssistantMessageData(
                turn: 0, step: 0, message: makeAssistant("回复"), stream: [])),
                surfaceOp: .append,
                sourceEventSeqs: [SessionSeq(unvalidated: 0)])
        }
    }

    @Test("tool/result 的替换只许改内容:改了 turn、error、meta 或消息身份都拒;只改内容放行")
    func toolResultReplaceOnlyContent() throws {
        let log = try SessionLog(id: "s")
        try appendTurnStart(log, turn: 0)
        try appendStepStart(log, turn: 0, step: 0)
        let original = try appendToolResult(log, turn: 0, step: 0, callId: "c1", text: "旧内容")

        // 改了内容之外的字段(turn):拒。
        #expect(throws: SessionError.self) {
            try log.append(.toolResult(ToolResultData(
                turn: 1, step: 0, message: makeToolResult("c1", "新内容", id: "t1"))),
                surfaceOp: .replace(startSeq: original.seq, endSeq: original.seq),
                sourceEventSeqs: [original.seq])
        }
        // 改了消息 id(消息身份必须保留):拒。
        #expect(throws: SessionError.self) {
            try log.append(.toolResult(ToolResultData(
                turn: 0, step: 0, message: makeToolResult("c1", "新内容", id: "另一个id"))),
                surfaceOp: .replace(startSeq: original.seq, endSeq: original.seq),
                sourceEventSeqs: [original.seq])
        }
        // 替换的目标不止一个节点(tool/result 必须恰好重写一个当前节点):拒。
        try appendUser(log, text: "顺带一条")
        #expect(throws: SessionError.self) {
            try log.append(.toolResult(ToolResultData(
                turn: 0, step: 0, message: makeToolResult("c1", "新内容"))),
                surfaceOp: .replace(startSeq: original.seq, endSeq: try SessionSeq(3)),
                sourceEventSeqs: [original.seq, try SessionSeq(3)])
        }
        // 只改内容:放行,原位插入;后来追加的 user 节点跟在新节点之后。
        let replacement = try log.append(.toolResult(ToolResultData(
            turn: 0, step: 0, message: makeToolResult("c1", "新内容"))),
            surfaceOp: .replace(startSeq: original.seq, endSeq: original.seq),
            sourceEventSeqs: [original.seq])
        let snapshot = try log.surface()
        #expect(snapshot.nodes == [replacement.seq, SessionSeq(unvalidated: 3)])
    }

    @Test("第 0 号节点的系统提示词只许 system/message 恰好替换单个节点")
    func systemHeadProtection() throws {
        let (log, system, user) = try makeLogWithSystemAndUser()
        // 用 user/message 换掉节点 0:拒。
        #expect(throws: SessionError.self) {
            try log.append(.userMessage(makeUser("抢头", id: "x1")),
                           surfaceOp: .replace(startSeq: system.seq, endSeq: system.seq),
                           sourceEventSeqs: [system.seq])
        }
        // 用 system/message 换掉一个跨两节点的区间:拒。
        #expect(throws: SessionError.self) {
            try log.append(.systemMessage(SystemMessageData(turn: 0, step: 0, message: makeSystem("新系统"))),
                           surfaceOp: .replace(startSeq: system.seq, endSeq: user.seq),
                           sourceEventSeqs: [system.seq, user.seq])
        }
        // system/message 恰好替换单个节点 0:放行,原位插入。
        let replacement = try log.append(.systemMessage(SystemMessageData(turn: 0, step: 0, message: makeSystem("新系统提示词"))),
                                         surfaceOp: .replace(startSeq: system.seq, endSeq: system.seq),
                                         sourceEventSeqs: [system.seq])
        let snapshot = try log.surface()
        #expect(snapshot.nodes.first == replacement.seq)
    }
}

@Suite("派生历史", .timeLimit(.minutes(1)))
struct DeriveMessagesTests {
    @Test("空内容的 system/developer/assistant 不产消息,但保留 surface 位置;空内容的 user 照产")
    func emptyContentRules() throws {
        let log = try SessionLog(id: "s")
        try appendTurnStart(log, turn: 0)
        try appendSystem(log, turn: 0, step: 0, text: "")
        // user 的空是 content 数组为空;带空文本块的内容不算空(DSH systemNodes 的 isEmpty 说法)。
        try log.append(.userMessage(UserMessage(id: "u-empty", content: [], source: .user)), surfaceOp: .append)
        try appendStepStart(log, turn: 0, step: 0)
        try log.append(.developerMessage(DeveloperMessageData(
            turn: 0, step: 0, message: DeveloperMessage(id: "d", content: [], source: .user))),
            surfaceOp: .append)
        try log.append(.assistantMessage(AssistantMessageData(
            turn: 0, step: 0, message: makeAssistant("", calls: []), stream: [])),
            surfaceOp: .append)
        let messages = try log.deriveMessages()
        // 只有空内容的 user 产出消息(空数组内容原样进历史)。
        #expect(messages.count == 1)
        #expect(messages[0].role == "user")
        #expect(messages[0].content.isEmpty)
        // surface 上四个节点都在:空 system、空 user、空 developer、空 assistant。
        let snapshot = try log.surface()
        #expect(snapshot.nodes.count == 4)
        #expect(snapshot.systemNodes.count == 1)
        #expect(snapshot.systemNodes[0].isEmpty == true)
    }

    @Test("替换后新节点原位插入;派生历史跟着变;replaceGeneration 与 contentGeneration 变化")
    func replacementRebuildsInPlace() throws {
        let log = try SessionLog(id: "s")
        try appendOneTurn(log, turn: 0)
        let before = try log.surface()
        #expect(before.replaceGeneration == 0)
        #expect(before.contentGeneration == 0)
        let messagesBefore = try log.deriveMessages()
        #expect(messagesBefore.map(\.role) == ["system", "user", "assistant", "tool"])

        // 压缩式替换:把用户消息与助手消息两个节点换成一个摘要 user/message。
        let nodes = before.nodes
        let summary = try log.append(.userMessage(makeUser("摘要", id: "summary")),
                                     surfaceOp: .replace(startSeq: nodes[1], endSeq: nodes[2]),
                                     sourceEventSeqs: [nodes[1], nodes[2]])
        let after = try log.surface()
        #expect(after.nodes == [nodes[0], summary.seq, nodes[3]])
        #expect(after.replaceGeneration == 1)
        #expect(after.contentGeneration == 1)
        let messagesAfter = try log.deriveMessages()
        #expect(messagesAfter.map(\.role) == ["system", "user", "tool"])
        #expect(messagesAfter[1].id == "summary")
    }

    @Test("增量派生与从头折结果相同")
    func incrementalMatchesFromScratch() throws {
        let log = try SessionLog(id: "s")
        try appendOneTurn(log, turn: 0)
        try appendOneTurn(log, turn: 1, userText: "第二轮")
        let nodes = try log.surface().nodes
        // 中途做一次替换,再追加一条工具结果。
        try log.append(.userMessage(makeUser("压缩", id: "c")),
                       surfaceOp: .replace(startSeq: nodes[1], endSeq: nodes[2]),
                       sourceEventSeqs: [nodes[1], nodes[2]])
        try appendToolResult(log, turn: 1, step: 0, callId: "c9")

        let incremental = try log.deriveMessages()
        let events = log.snapshotEvents()
        let folded = try foldSurface(events)
        let finalNodes = try log.surface().nodes
        let fromScratch = folded.nodes.compactMap { deriveEventMessage(events[$0.value], projectedMessages: folded.projectedMessages) }
        #expect(incremental == fromScratch)
        #expect(folded.nodes == finalNodes)
    }

    @Test("isAppendSurfaceEvent 与 isReplacementSurfaceEvent 区分人类记录与模型投影的来源")
    func appendVersusReplacementClassification() throws {
        let log = try SessionLog(id: "s")
        try appendTurnStart(log, turn: 0)
        let user = try appendUser(log, text: "第一版")
        let replacement = try log.append(.userMessage(makeUser("第二版", id: "r")),
                                         surfaceOp: .replace(startSeq: user.seq, endSeq: user.seq),
                                         sourceEventSeqs: [user.seq])
        #expect(isAppendSurfaceEvent(user))
        #expect(isReplacementSurfaceEvent(replacement))
        #expect(!isAppendSurfaceEvent(replacement))
    }
}

@Suite("请求头与路由折叠", .timeLimit(.minutes(1)))
struct RequestFoldTests {
    @Test("requestHeader 增量归并出最新快照;规范形式省略空字段")
    func requestHeaderFold() throws {
        let log = try SessionLog(id: "s")
        #expect(log.requestHeader() == nil)
        try appendTurnStart(log, turn: 0)
        let first = makeHeader(tools: [makeToolSchema("a"), makeToolSchema("b")])
        try log.append(.requestHeader(RequestHeaderData(header: first, reason: .initial)))
        #expect(log.requestHeader() == canonicalHeader(first))
        // 未变的头再记一条,归并结果不变。
        try log.append(.requestHeader(RequestHeaderData(header: first, reason: .series)))
        #expect(log.requestHeader() == canonicalHeader(first))
        // 新工具表。
        let second = makeHeader(tools: [makeToolSchema("c")])
        try log.append(.requestHeader(RequestHeaderData(header: second, reason: .change)))
        #expect(log.requestHeader() == canonicalHeader(second))
        // 折两遍,结果稳定(增量缓存)。
        #expect(log.requestHeader() == canonicalHeader(second))
    }

    @Test("requestContext 归并最新一条;增量读稳定")
    func requestContextFold() throws {
        let log = try SessionLog(id: "s")
        #expect(log.requestContext() == nil)
        try appendTurnStart(log, turn: 0)
        try log.append(.requestContext(RequestContext(provider: "p1", model: "m1", contextWindow: 1000)))
        try log.append(.requestContext(RequestContext(provider: "p2", model: "m2", contextWindow: 2000,
                                                      systemPromptUpdate: .inHistory)))
        let context = log.requestContext()
        #expect(context?.provider == "p2")
        #expect(context?.contextWindow == 2000)
        #expect(log.requestContext() == context)
    }

    @Test("toolHistory 折出基线声明与历史新增;series 重置基线;快照不可变")
    func toolHistoryFold() throws {
        let log = try SessionLog(id: "s")
        try appendTurnStart(log, turn: 0)
        let toolA = makeToolSchema("a")
        try appendHeader(log, tools: [toolA])
        // developer 消息激活 a。
        try log.append(.developerMessage(DeveloperMessageData(
            turn: 0, step: 0,
            message: DeveloperMessage(id: "d1", content: [ContentBlock.toolAddition(ToolAdditionBlock(toolName: "a"))], source: .user),
            headerSeq: try SessionSeq(1))),
            surfaceOp: .append)
        var history = try log.toolHistory()
        #expect(history.tools == [toolA])
        #expect(history.updates.count == 1)
        #expect(history.updates[0].messageId == "d1")
        #expect(history.updates[0].additions == [toolA])
        // 快照不可变:再追加头开启新系列,旧快照保持。
        let toolB = makeToolSchema("b")
        try log.append(.requestHeader(RequestHeaderData(
            header: EpochHeader(config: LlmCallConfig(provider: "p", model: "m"), tools: [toolB]),
            reason: .series)))
        #expect(history.tools == [toolA])
        history = try log.toolHistory()
        #expect(history.tools == [toolB])
        #expect(history.updates.isEmpty)
    }
}
