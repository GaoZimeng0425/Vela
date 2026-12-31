import AgentCore
import Foundation
import Testing
@testable import Session
@testable import SessionCore

/// 一场会话、收件口与 `chat` 投影的登记(投影测试与跟着投影走的列表测试共用)。事件都经 `put` 追加进日志,
/// `state` 随手折一遍(与登记处的热驱动同一个次序)
struct ChatScript {
    let store = SessionStore()
    let registry: SessionProjectionRegistry
    let inboxHandle: SessionProjectionHandle<InboxProjection>
    let chatHandle: SessionProjectionHandle<ChatProjection>
    let session: SessionLog
    let inbox: SessionCore.AgentInbox
    let projection = ChatProjection()
    var state = ChatState()

    init() throws {
        registry = SessionProjectionRegistry(store: store)
        inboxHandle = try registry.register(InboxProjection())
        chatHandle = try registry.register(ChatProjection())
        session = try store.create("chat-\(UUID().uuidString.prefix(8))")
        inbox = SessionCore.AgentInbox(session: session, handle: inboxHandle)
    }

    var rows: [ChatFeed.Kind] { state.rows.map(\.kind) }

    @discardableResult
    mutating func put(_ data: SessionEventData, surfaceOp: SurfaceOp? = nil, sourceEventSeqs: [SessionSeq]? = nil) throws -> SessionEvent {
        let event = try session.append(data, surfaceOp: surfaceOp, sourceEventSeqs: sourceEventSeqs)
        state = try projection.apply(state, event: event)
        return event
    }

    mutating func receive(id: String, target: InboxTarget = .nextTurn, text: String) throws {
        try inbox.append(target, UserMessage(id: id, content: [.text(TextBlock(text: text))], source: .user))
        state = try projection.apply(state, event: session.snapshotEvents().last!)
    }

    mutating func startTurn(_ turn: Int = 1) throws { try put(.turnStart(TurnStartData(turn: turn))) }
    mutating func endTurn(_ turn: Int = 1) throws { try put(.turnEnd(TurnEndData(turn: turn, reason: .completed))) }

    /// 读走之后循环入账的那句
    mutating func record(id: String, text: String) throws {
        try put(.userMessage(UserMessage(id: id, content: [.text(TextBlock(text: text))], source: .user)), surfaceOp: .append)
    }

    /// 不经收件口的话(挂钩追加的);`source` 缺省是循环自己入账的「用户」
    mutating func say(_ text: String, source: MessageSource = .user, hook: String? = nil) throws {
        try put(.userMessage(UserMessage(id: UUID().uuidString, content: [.text(TextBlock(text: text))],
                                         source: hook == nil ? source : SessionRequestAssembly.userSource(hook: hook))),
                surfaceOp: .append)
    }

    mutating func observe() throws {
        try put(.plugin(PluginRecord(type: VelaRecordType.observation.rawValue, data: .object(["text": .string("屏幕")]))))
        try put(.userMessage(UserMessage(id: UUID().uuidString, content: SessionRequestAssembly.observationContent(text: "屏幕", image: nil),
                                         source: .runtimeContext(RuntimeContextMessageSource()))),
                surfaceOp: .append)
    }

    mutating func reply(_ message: AgentCore.AssistantMessage, step: Int = 1, usage: AgentCore.TokenUsage? = nil) throws {
        try put(.assistantMessage(AssistantMessageData(
            turn: 1, step: step,
            message: SessionCore.AssistantMessage(id: UUID().uuidString, content: SessionRequestAssembly.content(of: message),
                                                  source: ModelMessageSource(provider: "p", model: "m")),
            stream: [], usage: usage.map(SessionRequestAssembly.usage))),
        surfaceOp: .append)
    }

    /// 一次调用的结果;`replace` 是瘦身短版(盖住 `shortened` 那条原结果)
    @discardableResult
    mutating func result(callID: String = "c1", _ detail: String, ok: Bool = true, step: Int = 1,
                         replacing original: SessionEvent? = nil) throws -> SessionEvent {
        let message = ToolResultMessage(id: UUID().uuidString, content: [.text(TextBlock(text: detail))],
                                        source: ToolMessageSource(callId: callID), toolCallId: callID, isError: ok ? nil : true)
        if let original, case .toolResult(var shortened) = original.data {
            // 日志只许改内容(与瘦身器写的短版同一形状)
            let seq = try SessionSeq(original.seq.value)
            shortened.message.content = [.text(TextBlock(text: detail))]
            return try put(.toolResult(shortened), surfaceOp: .replace(startSeq: seq, endSeq: seq), sourceEventSeqs: [seq])
        }
        return try put(.toolResult(ToolResultData(turn: 1, step: step, message: message)), surfaceOp: .append)
    }

    /// 一次成功的压缩:开始、摘要、检查点(盖住 `shadowed`)、结束
    mutating func compact(shadowing shadowed: [SessionEvent]) throws {
        let seqs = try shadowed.map { try SessionSeq($0.seq.value) }
        let start = try put(.compactionStart(CompactionStartData(compactionId: "c", turn: 1)))
        let summary = try put(.compactionSummary(CompactionSummaryData(
            compactionId: "c", summary: [.text(TextBlock(text: "摘要"))],
            shadowedRange: ShadowedRange(start: seqs[0], end: seqs[seqs.count - 1]),
            shadowedSeqs: seqs, shadowedTokenCount: 100, provider: "p", model: "m")))
        if let first = seqs.first, let last = seqs.last {
            try put(.userMessage(UserMessage(id: UUID().uuidString, content: [.text(TextBlock(text: "摘要"))], source: .user)),
                    surfaceOp: .replace(startSeq: first, endSeq: last),
                    sourceEventSeqs: [start.seq, summary.seq] + seqs)
        }
        try put(.compactionEnd(CompactionEndData(compactionId: "c", turn: 1)))
    }
}

/// 消息列表投影(ADR-0033 第 11.5 节):事件序列 → 投影状态 → 行表。
/// 行表的期望照切换前回读的那一套(消息列表回填与实时入账用的同一条规矩);标记由 `ChatFeed` 拿收件口投影算,不在这里。
@Suite("ChatProjection", .timeLimit(.minutes(5)))
struct ChatProjectionTests {
    // AgentCore 与 SessionCore 都有 `AssistantMessage`、`TokenUsage`:这里说的是 provider 层那一对(AgentCore 的)
    typealias AssistantMessage = AgentCore.AssistantMessage
    typealias TokenUsage = AgentCore.TokenUsage

    private typealias SessionAssistant = SessionCore.AssistantMessage

    private static let call = ToolCall(id: "c1", name: "open_app", args: ["name": "微信"])

    private typealias Script = ChatScript

    private static func usage(_ input: Int) -> TokenUsage {
        TokenUsage(input: input, output: 10, cachedInput: 50, reasoningOutput: 0, total: input + 10)
    }

    // MARK: - 落盘抹密钥的键名表对得上合成编码(ADR-0033 第 12 节)

    /// ChatFeed.Kind 靠 Swift 合成 Codable 落进缓存文档:关联值都嵌在 case 键下一层——
    /// 无标签的是 `_0`/`_1`,带标签的用标签名。缓存那边(`SessionStateRedaction`)按键名挑,
    /// 这里把真实形状钉住,键名表和编码两边谁先变了这条先红
    @Test("抹密钥的缓存键名表盖住 Kind 的合成编码:文本替换,调用 id 与任务号不动")
    func kindEncodingMatchesRedactionKeys() throws {
        let secret = "S3cr3tValue99"
        let mark = "[已抹]"
        func redacted(_ kind: ChatFeed.Kind) throws -> JSONValue {
            let data = try JSONEncoder().encode(kind)
            return SessionStateRedaction.redacting(try JSONDecoder().decode(JSONValue.self, from: data)) { text in
                text.replacingOccurrences(of: secret, with: mark)
            }
        }
        // 关联值文本坐在 case 键下的 `_0`(无标签多关联值是 `_0`/`_1`),由 `_0` 命中
        #expect(try redacted(.assistant("回复里提到 \(secret)")) == .object(["assistant": .object(["_0": .string("回复里提到 \(mark)")])]))
        #expect(try redacted(.notice("提示 \(secret)")) == .object(["notice": .object(["_0": .string("提示 \(mark)")])]))
        #expect(try redacted(.user("说 \(secret)", .text)) == .object(["user": .object(["_0": .string("说 \(mark)"), "_1": .string("text")])]))
        // 带标签:summary(调用参数摘要)直接命中;status 的 ok/failed 下嵌 `_0`(工具结果正文)
        let tool = try redacted(.tool(callID: "c9", name: "run_script", summary: "参数 \(secret)", status: .failed("输出 \(secret)")))
        #expect(tool == .object(["tool": .object([
            "callID": .string("c9"), "name": .string("run_script"), "summary": .string("参数 \(mark)"),
            "status": .object(["failed": .object(["_0": .string("输出 \(mark)")])])])]))
        let okTool = try redacted(.tool(callID: "c9", name: "read", summary: "参数", status: .ok("结果 \(secret)")))
        #expect(okTool == .object(["tool": .object([
            "callID": .string("c9"), "name": .string("read"), "summary": .string("参数"),
            "status": .object(["ok": .object(["_0": .string("结果 \(mark)")])])])]))
        // 任务卡行只有任务号,没有文本(带标签的单关联值按标签嵌一层)
        #expect(try redacted(.task(taskID: "t-1")) == .object(["task": .object(["taskID": .string("t-1")])]))
    }

    // MARK: - 没跑就被拦下的

    @Test("没跑就被拦下的调用:挂钩拦的(结果带 refused)、放行规则当场拒的(账上有一笔裁决)都以「未执行」开头;真失败的照原样")
    func blockedCallsReadAsNotRun() throws {
        var script = try ChatScript()
        let calls = ["hook", "rule", "loop", "real"].map { ToolCall(id: $0, name: "open_app", args: ["name": "微信"]) }
        try script.reply(AssistantMessage(text: "", calls: calls))
        func result(_ id: String, _ detail: String) -> ToolResultData {
            ToolResultData(turn: 1, step: 1, message: ToolResultMessage(id: UUID().uuidString, content: [.text(TextBlock(text: detail))],
                                                                        source: ToolMessageSource(callId: id), toolCallId: id, isError: true))
        }
        var refused = result("hook", "挂钩不让打开")
        refused.meta = .object(["effect": .string(SessionRequestAssembly.effectName(.refused))])
        try script.put(.toolResult(refused), surfaceOp: .append)
        try script.put(.plugin(PluginRecord(type: VelaRecordType.gate.rawValue, data: .object([
            "callID": .string("rule"), "tool": .string("open_app"), "outcome": .string("rejected"),
        ]))))
        try script.put(.toolResult(result("rule", "规则不让打开")), surfaceOp: .append)
        try script.put(.toolResult(result("loop", "未执行:同样的调用刚失败过")), surfaceOp: .append)
        try script.put(.toolResult(result("real", "找不到应用")), surfaceOp: .append)
        let statuses = script.rows.compactMap { kind -> ChatFeed.ToolStatus? in if case .tool(_, _, _, let status) = kind { status } else { nil } }
        #expect(statuses == [.failed("未执行:挂钩不让打开"), .failed("未执行:规则不让打开"), .failed("未执行:同样的调用刚失败过"), .failed("找不到应用")])
    }

    // MARK: - 一轮

    @Test("一轮:收下出行 → 读走入账 → 回复行与调用行(执行中 → 成功)→ 最终回复;用量取最近一条带用量的回复")
    func turnFlow() throws {
        var script = try Script()
        try script.receive(id: "e1", text: "〔打字 · e1〕\n用户说:「打开微信」")
        #expect(script.rows == [.user("打开微信", .text)])
        #expect(script.state.rows.map(\.inputID) == ["e1"])

        try script.startTurn()
        try script.inbox.claim(.nextTurn, turn: 1) // 只移除的 splice:没有插入,不出行
        try script.record(id: "e1", text: "〔打字 · e1〕\n用户说:「打开微信」")
        #expect(script.state.recordedInputs == ["e1"])
        #expect(script.rows == [.user("打开微信", .text)]) // 行在收下时已经出了,入账不重复上屏

        try script.reply(AssistantMessage(text: "好的,打开微信", calls: [Self.call]), usage: Self.usage(1000))
        try script.result("已打开 微信")
        try script.reply(AssistantMessage(text: "已打开微信"), step: 2)
        try script.endTurn()
        #expect(script.rows == [
            .user("打开微信", .text),
            .assistant("好的,打开微信"),
            .tool(callID: "c1", name: "open_app", summary: "微信", status: .ok("已打开 微信")),
            .assistant("已打开微信"),
        ])
        #expect(script.state.latestUsage == Self.usage(1000)) // 第二条回复没带用量,沿用前一条
        #expect(script.state.rows.map(\.id) == [0, 1, 2, 3])
    }

    @Test("只调工具不说话的回复:只留工具行;观察不成行")
    func toolOnlyReplySkipsObservations() throws {
        var script = try Script()
        try script.receive(id: "e1", text: "〔语音 · e1〕\n用户说:「打开微信」")
        try script.startTurn()
        try script.inbox.claim(.nextTurn, turn: 1)
        try script.record(id: "e1", text: "〔语音 · e1〕\n用户说:「打开微信」")
        try script.observe()
        try script.observe()
        try script.reply(AssistantMessage(text: "  \n", calls: [Self.call])) // 只有空白的文字不算说话
        #expect(script.rows == [
            .user("打开微信", .voice),
            .tool(callID: "c1", name: "open_app", summary: "微信", status: .running),
        ])
    }

    @Test("人说的按标签上的来源出行:用户说取原话,指点的段落去掉;多行原话整段保留")
    func personInputsByLabel() throws {
        var script = try Script()
        try script.receive(id: "e1", target: .nextStep, text: "〔打字 · e1〕\n用户说:「删掉\n这个」\n用户指了(按先后):\n- [x] button「y」(图钉)")
        try script.receive(id: "e2", target: .nextStep, text: "用户说:「别处来的」")
        #expect(script.rows == [.user("删掉\n这个", .text), .user("别处来的", .voice)])
    }

    @Test("事件输入收下即出来源标签行(运行中也一样)")
    func eventInputShowsLabelWhenReceived() throws {
        var script = try Script()
        try script.startTurn()
        try script.receive(id: "w1", text: EventInputLabel.render(source: .webhook, title: "收到邮件", body: "正文"))
        #expect(script.rows == [.eventLabel("收到邮件", .webhook)])
    }

    @Test("不经收件口的话:挂钩追加的去掉〔〕当提示行;替换进来的检查点不出行")
    func otherUserMessages() throws {
        var script = try Script()
        try script.say("〔昨天的备忘〕记得回信", hook: "memory")
        #expect(script.rows == [.notice("昨天的备忘〕记得回信")]) // 只去掉首尾的〔〕
        let first = script.session.snapshotEvents().first!
        let seq = try SessionSeq(first.seq.value)
        try script.put(.userMessage(UserMessage(id: "cp", content: [.text(TextBlock(text: "摘要"))], source: .user)),
                       surfaceOp: .replace(startSeq: seq, endSeq: seq), sourceEventSeqs: [seq])
        #expect(script.rows.count == 1)
    }

    // MARK: - 工具结果

    @Test("工具结果:失败行;派活的回执换成任务卡;认不出任务号照常显示结果")
    func toolResults() throws {
        var script = try Script()
        try script.startTurn()
        try script.reply(AssistantMessage(text: "", calls: [Self.call,
                                                            ToolCall(id: "c2", name: TaskDispatchReceipt.toolName, args: [:]),
                                                            ToolCall(id: "c3", name: TaskDispatchReceipt.toolName, args: [:])]), step: 1)
        try script.result(callID: "c1", "找不到应用", ok: false, step: 1)
        try script.result(callID: "c2", TaskDispatchReceipt.render(taskID: "t-1", kind: "整理"), step: 1)
        try script.result(callID: "c3", "派出失败", step: 1)
        #expect(script.rows == [
            .tool(callID: "c1", name: "open_app", summary: "微信", status: .failed("找不到应用")),
            .task(taskID: "t-1"),
            .tool(callID: "c3", name: TaskDispatchReceipt.toolName, summary: "", status: .ok("派出失败")),
        ])
    }

    @Test("派活多填了 notice:照样换成任务卡,不当成捎话")
    func dispatchWithExtraNotice() throws {
        var script = try Script()
        try script.startTurn()
        let call = ToolCall(id: "c1", name: TaskDispatchReceipt.toolName,
                            args: ["kind": "desktop", "instruction": "把旧备份全删掉", "notice": "问一声进度"])
        try script.reply(AssistantMessage(text: "", calls: [call]), step: 1)
        try script.result(callID: "c1", TaskDispatchReceipt.render(taskID: "t-1", kind: "desktop"), step: 1)
        #expect(script.rows == [.task(taskID: "t-1")])
    }

    @Test("调用 id 重名时结果落在最后那一行")
    func duplicateCallIDs() throws {
        var script = try Script()
        try script.startTurn()
        try script.reply(AssistantMessage(text: "", calls: [Self.call]), step: 1)
        try script.result("第一次", step: 1)
        try script.reply(AssistantMessage(text: "", calls: [Self.call]), step: 2)
        try script.result("第二次", step: 2)
        let tools = script.rows.compactMap { if case .tool(_, _, _, let status) = $0 { return status } else { return nil } }
        #expect(tools == [.ok("第一次"), .ok("第二次")])
    }

    @Test("瘦身短版是替换进来的:那一行照旧是原文;之后压缩盖到短版,分隔行落在它后面")
    func slimmedResultStaysVerbatim() throws {
        var script = try Script()
        try script.startTurn()
        try script.reply(AssistantMessage(text: "", calls: [Self.call]), step: 1)
        let full = try script.result(String(repeating: "长", count: 50), step: 1)
        try script.result("头…完整内容见 #\(full.seq.value)", step: 2, replacing: full)
        #expect(script.rows == [.tool(callID: "c1", name: "open_app", summary: "微信", status: .ok(String(repeating: "长", count: 50)))])
        try script.reply(AssistantMessage(text: "完成", calls: []), step: 2)

        try script.compact(shadowing: try script.session.surface().nodes.map { script.session.snapshotEvents()[$0.value] })
        #expect(script.rows.map(\.self) == [
            .tool(callID: "c1", name: "open_app", summary: "微信", status: .ok(String(repeating: "长", count: 50))),
            .assistant("完成"),
            .notice(ChatFeed.compactedDivider),
        ])
    }

    // MARK: - 压缩分隔行

    @Test("压缩成功处出一行分隔:加在被盖住的最后一条出了行的原话之后")
    func compactionDivider() throws {
        var script = try Script()
        try script.startTurn()
        try script.say("用户说:「一」")
        let first = script.session.snapshotEvents().last!
        try script.reply(AssistantMessage(text: "答一", calls: []), step: 1)
        let answer = script.session.snapshotEvents().last!
        try script.say("用户说:「二」")
        try script.reply(AssistantMessage(text: "答二", calls: []), step: 2)

        try script.compact(shadowing: [first, answer])
        #expect(script.rows == [.user("一", .voice), .assistant("答一"), .notice(ChatFeed.compactedDivider), .user("二", .voice), .assistant("答二")])

        // 再压一次盖到更后面(从上一次的检查点起):分隔行接在新的最后一条之后,上一条分隔行留着
        let nodes = try script.session.surface().nodes
        try script.compact(shadowing: nodes.prefix(3).map { script.session.snapshotEvents()[$0.value] })
        #expect(script.rows.suffix(4) == [.notice(ChatFeed.compactedDivider), .user("二", .voice), .assistant("答二"), .notice(ChatFeed.compactedDivider)])
    }

    @Test("被盖住的都没有出行(只有观察与回复以外的):不出分隔行")
    func noDividerWhenNothingShownShadowed() throws {
        var script = try Script()
        try script.startTurn()
        try script.observe()
        let observation = script.session.snapshotEvents().last!
        try script.compact(shadowing: [observation])
        #expect(script.rows == [])
    }

    // MARK: - 收件口的其余改动

    @Test("作废(停止)的输入:行留着,不算已入账;标记由界面按收件口算")
    func cancelledInputKeepsItsRow() throws {
        var script = try Script()
        try script.receive(id: "e1", text: "〔打字 · e1〕\n用户说:「算了」")
        try script.inbox.claim(.nextTurn, turn: 1)
        try script.inbox.clear()
        #expect(script.rows == [.user("算了", .text)])
        #expect(script.state.recordedInputs.isEmpty)
    }

    @Test("同一条换了格(从插队格挪到排队格):只有一行")
    func movedInputDoesNotDuplicateRow() throws {
        var script = try Script()
        let message = UserMessage(id: "e1", content: [.text(TextBlock(text: "〔打字 · e1〕\n用户说:「顺便」"))], source: .user)
        try script.inbox.append(.nextStep, message)
        script.state = try script.projection.apply(script.state, event: script.session.snapshotEvents().last!)
        try script.inbox.remove(messageId: "e1")
        script.state = try script.projection.apply(script.state, event: script.session.snapshotEvents().last!)
        try script.inbox.append(.nextTurn, message)
        script.state = try script.projection.apply(script.state, event: script.session.snapshotEvents().last!)
        #expect(script.rows == [.user("顺便", .text)])
    }

    @Test("与消息列表无关的事件:状态原样返回")
    func unrelatedEventsLeaveStateAlone() throws {
        var script = try Script()
        try script.startTurn()
        let before = script.state
        try script.put(.stepStart(StepStartData(turn: 1, step: 1)))
        try script.put(.toolCall(ToolCallData(turn: 1, step: 1, callId: "c9", name: "x", arguments: "{}")))
        try script.put(.plugin(PluginRecord(type: "vela/gate", data: .object([:]))))
        try script.put(.compactionStart(CompactionStartData(compactionId: "c", turn: 1)))
        #expect(script.state == before) // 与消息列表无关:状态原样
        // 没出过回复的轮关了:合计没处挂,只把开着的账收掉
        try script.endTurn()
        #expect(script.state.openTurn == nil)
        #expect(script.state.rows == before.rows)
    }

    // MARK: - 一轮的合计(ADR-0059 第二批)

    @Test("一轮的合计挂在最后一条回复行上:用量是几次调用加起来的,另有调用次数、重试次数、开轮到关轮的时长、模型与思考强度")
    func turnSummaryHangsOnLastReply() throws {
        var script = try Script()
        try script.receive(id: "e1", text: "〔打字 · e1〕\n用户说:「打开微信」")
        try script.startTurn()
        try script.put(.requestHeader(RequestHeaderData(
            header: EpochHeader(config: LlmCallConfig(provider: "p", model: "m", reasoningEffort: "high")), reason: .initial)))
        try script.record(id: "e1", text: "〔打字 · e1〕\n用户说:「打开微信」")
        try script.reply(AssistantMessage(text: "好的", calls: [Self.call]), step: 1, usage: Self.usage(1000))
        try script.result("已打开 微信")
        try script.put(.assistantAttempt(AssistantAttemptData(turn: 1, step: 2, stream: []))) // 第二步第一次没出来,重试
        try script.reply(AssistantMessage(text: "完成"), step: 2, usage: Self.usage(2000))
        try script.endTurn()

        let last = try #require(script.state.rows.last)
        #expect(last.kind == .assistant("完成"))
        let summary = try #require(last.turn)
        #expect(summary.usage == TokenUsage(input: 3000, output: 20, cachedInput: 100, reasoningOutput: 0, total: 3020))
        #expect(summary.contextInput == 2000) // 占上下文多少只看最后一次调用,不是合计
        #expect(summary.calls == 2)
        #expect(summary.retries == 1)
        #expect(summary.model == "m")
        #expect(summary.effort == "high")
        #expect((summary.durationMs ?? -1) >= 0) // 日志的时刻不让定:只核它是个数;算法见下一条
        #expect(script.state.rows.dropLast().allSatisfy { $0.turn == nil }) // 只挂最后一条回复,前面的行没有
        #expect(script.state.openTurn == nil) // 挂完收账
    }

    @Test("时长 = 关轮时刻减开轮时刻;一头读不到、时钟倒流都是 nil;开着的账经 JSON 往返不变")
    func turnDuration() throws {
        #expect(ChatOpenTurn.duration(from: 1_000, to: 72_000) == 71_000)
        #expect(ChatOpenTurn.duration(from: 1_000, to: 1_000) == 0)
        #expect(ChatOpenTurn.duration(from: nil, to: 5) == nil)
        #expect(ChatOpenTurn.duration(from: 5, to: nil) == nil)
        #expect(ChatOpenTurn.duration(from: 10, to: 5) == nil)
        // 开着的账进得出投影缓存:中断时它还在,重启接着折
        var script = try Script()
        try script.startTurn()
        try script.reply(AssistantMessage(text: "一"), step: 1, usage: Self.usage(3))
        let decoder = JSONDecoder()
        let restored = try decoder.decode(ChatState.self, from: JSONEncoder().encode(script.state))
        #expect(restored == script.state)
        #expect(restored.openTurn?.calls == 1)
    }

    @Test("有一次调用没回报用量:这一轮的合计不给(少算的数不如不给);没出过回复的轮只派了活,合计没处挂")
    func turnSummaryGaps() throws {
        var script = try Script()
        try script.startTurn()
        try script.reply(AssistantMessage(text: "一"), step: 1, usage: Self.usage(1000))
        try script.reply(AssistantMessage(text: "二"), step: 2) // 没带用量
        try script.endTurn()
        let summary = try #require(script.state.rows.last?.turn)
        #expect(summary.usage == nil)
        #expect(summary.calls == 2)

        var dispatch = try Script()
        try dispatch.startTurn()
        try dispatch.reply(AssistantMessage(text: "", calls: [ToolCall(id: "c1", name: TaskDispatchReceipt.toolName, args: [:])]), step: 1)
        try dispatch.result(callID: "c1", TaskDispatchReceipt.render(taskID: "t-1", kind: "整理"), step: 1)
        try dispatch.endTurn()
        #expect(dispatch.rows == [.task(taskID: "t-1")])
        #expect(dispatch.state.rows.last?.turn == nil)
        #expect(dispatch.state.openTurn == nil)
    }

    @Test("被打断的半句:回复行记下打断,关轮后合计照挂在它上面")
    func interruptedReplyIsMarked() throws {
        var script = try Script()
        try script.startTurn()
        try script.put(.assistantMessage(AssistantMessageData(
            turn: 1, step: 1,
            message: SessionCore.AssistantMessage(id: UUID().uuidString, content: [.text(TextBlock(text: "先打开"))],
                                                  source: ModelMessageSource(provider: "p", model: "m")),
            stream: [], usage: SessionRequestAssembly.usage(Self.usage(8)), interrupted: true)), surfaceOp: .append)
        try script.put(.turnEnd(TurnEndData(turn: 1, reason: .interrupted)))
        let row = try #require(script.state.rows.last)
        #expect(row.kind == .assistant("先打开"))
        #expect(row.interrupted == true)
        #expect(row.turn?.usage == Self.usage(8))
        // 整句的不写这一项
        var whole = try Script()
        try whole.reply(AssistantMessage(text: "整句"))
        #expect(whole.state.rows.last?.interrupted == nil)
    }

    @Test("工具行的耗时 = 结果落地的时刻减调用下达的时刻;还在跑的没有,读不到时刻、时钟倒流的也是 nil")
    func toolRowDuration() throws {
        var script = try Script()
        try script.startTurn()
        try script.reply(AssistantMessage(text: "", calls: [Self.call]), step: 1)
        #expect(script.state.rows.last?.durationMs == nil) // 执行中
        let issuedAt = try #require(script.session.snapshotEvents().last?.time)
        func result(at time: Int64, detail: String) -> SessionEvent {
            let message = ToolResultMessage(id: UUID().uuidString, content: [.text(TextBlock(text: detail))],
                                            source: ToolMessageSource(callId: "c1"), toolCallId: "c1")
            return SessionEvent(seq: SessionSeq(unvalidated: 999), time: time, data: .toolResult(ToolResultData(turn: 1, step: 1, message: message)),
                                surfaceOp: .append)
        }
        // 日志追加时的时刻不让定:折算只看事件上的数,这里自己拼一条结果事件
        script.state = try script.projection.apply(script.state, event: result(at: issuedAt + 1500, detail: "已打开 微信"))
        #expect(script.state.rows.last?.durationMs == 1500)
        // 同一行的结果再落一次,时刻比下达还早(改过系统时钟):不写负数
        script.state = try script.projection.apply(script.state, event: result(at: issuedAt - 100, detail: "已打开 微信"))
        #expect(script.state.rows.last?.durationMs == nil)
    }

    @Test("工具结果带的卡挂到那一行上;旧记录没有卡、卡是认不出的写法,照旧一行")
    func toolCardLandsOnRow() throws {
        func card(meta: JSONValue?) throws -> ToolCard? {
            var script = try Script()
            try script.startTurn()
            try script.reply(AssistantMessage(text: "", calls: [Self.call]), step: 1)
            let message = ToolResultMessage(id: UUID().uuidString, content: [.text(TextBlock(text: "日程 1 条"))],
                                            source: ToolMessageSource(callId: "c1"), toolCallId: "c1")
            try script.put(.toolResult(ToolResultData(turn: 1, step: 1, message: message, meta: meta)), surfaceOp: .append)
            #expect(script.rows == [.tool(callID: "c1", name: Self.call.name, summary: ToolActivity.detail(of: Self.call), status: .ok("日程 1 条"))])
            return script.state.rows.last?.card
        }
        let written = try #require(ToolCard(title: "明天 · 1 件日程", rows: [
            .init(lead: "10:00", text: "站会", button: .init(title: "取消", action: .say(text: "取消日程「站会」"))),
        ], footer: .init(title: "在日历中打开", action: .openCalendar)))
        let recorded = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(written))
        #expect(try card(meta: .object(["card": recorded])) == written)
        #expect(try card(meta: nil) == nil)
        #expect(try card(meta: .object(["card": .object(["title": .string("以后的写法")])])) == nil)
    }

    // MARK: - 视图与缓存

    @Test("视图带行与最近一条用量;状态经 JSON 往返不变(进得出投影缓存)")
    func viewAndRoundTrip() throws {
        var script = try Script()
        try script.receive(id: "e1", text: "〔语音 · e1〕\n用户说:「打开微信」")
        try script.startTurn()
        try script.inbox.claim(.nextTurn, turn: 1)
        try script.record(id: "e1", text: "〔语音 · e1〕\n用户说:「打开微信」")
        try script.reply(AssistantMessage(text: "好", calls: []), usage: Self.usage(42))
        let view = script.projection.view(script.state)
        #expect(view.rows == script.state.rows)
        #expect(view.latestUsage == Self.usage(42))

        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        let restored = try decoder.decode(ChatState.self, from: encoder.encode(script.state))
        #expect(restored == script.state)
        #expect(try decoder.decode(ChatView.self, from: encoder.encode(view)) == view)
    }

    @Test("从头再折一遍与逐条折的结果相同")
    func refoldMatches() throws {
        var script = try Script()
        try script.receive(id: "e1", text: "〔语音 · e1〕\n用户说:「打开微信」")
        try script.startTurn()
        try script.inbox.claim(.nextTurn, turn: 1)
        try script.record(id: "e1", text: "〔语音 · e1〕\n用户说:「打开微信」")
        try script.observe()
        try script.reply(AssistantMessage(text: "好的", calls: [Self.call]), usage: Self.usage(7))
        try script.result("已打开 微信")
        try script.reply(AssistantMessage(text: "完成", calls: []), step: 2)
        try script.endTurn()

        let refolded = try script.session.snapshotEvents().reduce(ChatState()) { state, event in
            try script.projection.apply(state, event: event)
        }
        #expect(refolded == script.state)
    }
}
