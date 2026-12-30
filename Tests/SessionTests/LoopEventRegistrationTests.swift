import AgentCore
import Foundation
import SessionCore
import Testing
@testable import Session

/// 两个运行器往事件实例上注册(ADR-0028 第 1 节第 6 条;ADR-0033 第 11.3 节:入账、读进输入、请求配置、
/// 压缩入账四种播报退役,日志由循环自己写,界面订阅投影变更——「事件先于投影先于界面」)。
@MainActor
@Suite("运行器接事件实例", .timeLimit(.minutes(5)))
struct LoopEventRegistrationTests {
    // AgentCore 与 SessionCore 都有 `AssistantMessage`:这里说的是 provider 层那个(AgentCore 的)
    typealias AssistantMessage = AgentCore.AssistantMessage

    /// 带锁的记事本(@Sendable 闭包里写)
    final class Notes: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String] = []
        func note(_ text: String) { lock.withLock { items.append(text) } }
        var all: [String] { lock.withLock { items } }
    }

    /// 干活 Agent 的进度记录(makeEvents 的 progress 是 @MainActor 闭包,测试在主线程上收)
    final class ProgressNotes {
        private(set) var all: [WorkerTaskProgress] = []
        func add(_ progress: WorkerTaskProgress) { all.append(progress) }
    }

    private static func tail(_ text: String) -> any RuntimeContextProviding {
        struct Fixed: RuntimeContextProviding {
            let text: String
            func render() async -> String { text }
        }
        return Fixed(text: text)
    }

    @Test("主 Agent 的事件实例长住:跨轮不重建;留状态的挂钩靠「运行开始」归零")
    func mainEventsLiveAcrossTurns() async {
        let model = LedgerScriptedModel([AssistantMessage(text: "一"), AssistantMessage(text: "二")])
        let main = makeMainRunner(model)
        let events = main.events
        await main.run(typed: "第一句")
        await main.run(typed: "第二句")
        #expect(main.events === events)
    }

    @Test("主 Agent:运行器自己接的四种播报排最前;状态块、记忆目录挂在步边界上;重试策略、收尾一问、空转识别、调用规则各挂各的点;已退役的四种播报上没有挂钩")
    func mainRegistrations() async {
        let main = MainAgentRunner(model: LedgerScriptedModel([]), tools: LedgerQuickTools(), status: LedgerSilentPanel(),
                                   feed: ChatFeed(), context: Self.tail("状态"), memoryCatalog: Self.tail("目录"))
        // 运行器自己的消息列表与浮窗,排最前(注册的先后就是收到的先后)
        for names in [main.events.hookNames(for: Thinking.self),
                      main.events.hookNames(for: TextDelta.self), main.events.hookNames(for: Executing.self)] {
            #expect(names == ["主 Agent 运行器"])
        }
        // 开头输入入账时:运行器记本轮输入,空转识别跟着重数
        #expect(main.events.hookNames(for: InputDidArrive.self) == ["主 Agent 运行器", "空转识别"])
        // 步边界:状态块、记忆目录现画尾部,空转识别收口
        #expect(main.events.hookNames(for: StepBoundary.self) == ["状态块", "记忆目录", "空转识别"])
        // 调用编排:空转识别先拦同参数重复,调用规则照着前面定下的走
        #expect(main.events.hookNames(for: PlanCalls.self) == ["空转识别", "调用规则"])
        // 重试策略挂在「请求出错后」与「回复入账前」(浮窗交回)、「运行结束」上;收尾一问挂在「一轮收尾」上
        #expect(main.events.hookNames(for: RequestDidFail.self) == ["重试策略"])
        #expect(main.events.hookNames(for: ReplyWillRecord.self) == ["重试策略"])
        #expect(main.events.hookNames(for: RunDidEnd.self) == ["重试策略"])
        #expect(main.events.hookNames(for: TurnWillEnd.self) == ["收尾一问"])
        // 已退役的四种播报(ADR-0033 第 11.3 节)上没有挂钩:循环自己写日志,界面订阅投影
        #expect(main.events.hookNames(for: Appended.self).isEmpty)
        #expect(main.events.hookNames(for: InputRead.self).isEmpty)
        #expect(main.events.hookNames(for: RequestAppended.self).isEmpty)
        #expect(main.events.hookNames(for: CompactionAppended.self).isEmpty)
        #expect(main.events.hookNames(for: ToolFinished.self).isEmpty)
    }

    @Test("晚注册的挂钩看到回复时:事件已提交、投影已折好(ADR-0033 第 11.3 节「事件先于投影先于界面」);消息列表随后那一拍才上屏")
    func logAndProjectionBeforeLaterHooks() async throws {
        let (sessions, root) = try tempSessions("journal-first")
        defer { try? FileManager.default.removeItem(at: root) }
        let feed = ChatFeed()
        let model = LedgerScriptedModel([
            AssistantMessage(text: "", calls: [ToolCall(id: "c1", name: "shell", args: [:])]),
            AssistantMessage(text: "办好了"),
        ])
        let main = makeMainRunner(model, sessions: sessions, feed: feed)
        let notes = Notes()
        // 挂钩在循环的任务里同步跑:此刻只读日志与投影,不碰主线程
        main.events.on("事后看") { [weak sessions, notes] (_: ToolFinished) in
            guard let sessions, let session = sessions.store.list().first(where: { $0.header.vela?.kind == AgentSessions.dialogueKind }) else { return }
            // 事件先于投影:append 同步提交,回调里读到的日志已含这条回复与这次调用
            let events = session.snapshotEvents()
            let inLog = events.contains { event in
                guard case .assistantMessage(let data) = event.data else { return false }
                return data.message.content.contains { if case .toolCall(let call) = $0 { return call.id == "c1" } else { return false } }
            } && events.contains { if case .toolCall(let call) = $0.data { call.callId == "c1" } else { false } }
            // 投影也已折好(登记处的热驱动在 append 里同步跑完):调用行已在
            let folded = (try? sessions.chatHandle.stateOf(session))?.rows.contains { row in
                if case .tool = row.kind { return true } else { return false }
            } == true
            notes.note("日志:\(inLog) 投影:\(folded)")
        }
        await main.run(typed: "第一句")
        #expect(notes.all == ["日志:true 投影:true"])
        // 消息列表跟着投影走,主线程那一拍之后调用行与回复行都上屏
        #expect(await feedSettled { feed.messages.contains { if case .tool = $0.kind { true } else { false } } })
        #expect(feed.messages.contains { if case .assistant(let text) = $0.kind { text == "办好了" } else { false } })
    }

    @Test("干活 Agent:运行器自己接的两种排最前,再是尾部与空转识别;进度与读到的条数经实例报上来")
    func workerRegistration() async throws {
        let runner = WorkerAgentRunner(profile: .desktop, occupancy: ScreenOccupancy(), model: ControlledModel([]), tools: FakeWorkerTools(),
                                       sensors: BlankScreenSensor(), approvals: TaskCardApprover(), permissions: PermissionState(),
                                       frontmostBundleID: { nil }, landing: { $0 })
        let progress = ProgressNotes()
        let (events, counter) = runner.makeEvents { progress.add($0) }
        // 捎话读进来与执行完,运行器自己接(报进度、数捂话),排最前
        #expect(events.hookNames(for: InputDidArrive.self) == ["干活 Agent 运行器", "空转识别"])
        #expect(events.hookNames(for: ToolFinished.self) == ["干活 Agent 运行器"])
        #expect(events.hookNames(for: Executing.self) == ["干活 Agent 运行器"])
        // 步边界:运行器补报上一步被循环拦下的调用,再是状态块(给了 context 才挂)与空转识别;这里没给 context
        #expect(events.hookNames(for: StepBoundary.self) == ["干活 Agent 运行器", "空转识别"])
        #expect(events.hookNames(for: Appended.self).isEmpty) // 入账播报退役(ADR-0033 第 11.3 节)
        // 报上来的进度与读到的条数
        try await events.emit(ToolFinished(call: ToolCall(id: "c1", name: "click"), result: .success("click 完成\n第二行不进进度")))
        try await events.emit(InputDidArrive(text: "捎话", id: "event:9", seq: 3, opening: false))
        #expect(progress.all == [.step(tool: "click", note: "click 完成", callID: "c1", detail: "", ok: true)])
        #expect(counter.read == 1)
    }

    @Test("一轮开头的几条输入:各问一次「用户的话进来时」,挂钩追加的条目紧跟在各自的话后面,序号相邻;序号认循环报的")
    func openingSeqsComeFromTheLoop() async throws {
        let (sessions, root) = try tempSessions("opening-seqs")
        defer { try? FileManager.default.removeItem(at: root) }
        let model = ControlledModel([ControlledModel.say("好"), ControlledModel.say("都收到了")])
        let main = makeMainRunner(model, sessions: sessions)
        main.events.on("跟着说") { (event: InputDidArrive) -> AddedEntries in
            event.opening ? AddedEntries(["跟着 \(event.id ?? "")"]) : .noOpinion
        }
        // 第一轮收尾的那一刻到了两句话:收件口还开着,进插队格;下一轮一起开头
        main.events.on("赶在收尾") { [weak main] (_: RunDidEnd) in
            guard let main else { return }
            _ = await MainActor.run { () -> [Bool] in
                [main.receive(.person(id: "event:2", source: .text, transcript: "第二句")),
                 main.receive(.person(id: "event:3", source: .text, transcript: "第三句"))]
            }
        }
        main.receive(.person(id: "event:1", source: .text, transcript: "第一句"))
        await main.settle()
        #expect(model.requests.count == 2)

        // 日志上:每条开头的话后面紧跟一条挂钩追加的;序号相邻、按对话顺序
        let session = try #require(main.session)
        let events = session.snapshotEvents()
        func messageSeq(of id: String) throws -> Int {
            try #require(events.first { event in
                guard case .userMessage(let message) = event.data else { return false }
                return message.id == id
            }?.seq.value)
        }
        let first = try messageSeq(of: "event:1")
        let second = try messageSeq(of: "event:2")
        let third = try messageSeq(of: "event:3")
        for (seq, id) in [(first, "event:1"), (second, "event:2"), (third, "event:3")] {
            guard let follower = events[safe: seq + 1], case .userMessage(let after) = follower.data else {
                Issue.record("话后面没有紧跟的挂钩条目")
                return
            }
            #expect(SessionRequestAssembly.text(of: after.content) == "跟着 \(id)")
        }
        #expect(third - second == 2) // 一条话 + 它的挂钩条目
        // 这一轮用户的话(记笔记核出处用):两句各是自己的序号(循环报的「将要入账的序号」与实际落下的相同)
        #expect(main.turnUserInputs.map(\.inputID) == ["event:2", "event:3"])
        #expect(main.turnUserInputs.map(\.ledgerSeq) == [second, third])
        #expect(main.turnUserInputs.map(\.said) == ["第二句", "第三句"])
    }

    @Test("挂钩追加的条目带着「哪个挂钩加的」落盘,读回时还在;早先的记录没有这个字段照样读回")
    func hookMarkJournaled() async throws {
        let (sessions, root) = try tempSessions("hook-mark")
        defer { try? FileManager.default.removeItem(at: root) }
        let main = makeMainRunner(LedgerScriptedModel([AssistantMessage(text: "好")]), sessions: sessions)
        main.events.on("跟着说") { (_: InputDidArrive) -> AddedEntries in AddedEntries(["跟着说的"]) }
        await main.run(typed: "看日志")
        let session = try #require(main.session)
        try await sessions.store.flush(session)
        let events = try await sessions.events(of: session.id)
        let hooked = try #require(events.last { event in
            guard case .userMessage(let message) = event.data else { return false }
            return SessionRequestAssembly.text(of: message.content) == "跟着说的"
        })
        guard case .userMessage(let message) = hooked.data, hooked.surfaceOp == .append,
              case .unknown(let kind, let fields) = message.source else {
            Issue.record("挂钩追加的条目应当带挂钩名")
            return
        }
        #expect(kind == "vela/hook")
        #expect(fields["hook"] == .string("跟着说"))
        // 早先的记录(ItemRecord)没有挂钩字段:照样读回
        let legacy = try JSONDecoder().decode(ItemRecord.self, from: Data(#"{"role":"user","text":"旧","ledgerSeq":7}"#.utf8))
        #expect(legacy.hook == nil)
        #expect(legacy.ledgerEntry?.hook == nil)
    }

    // MARK: - 挂别的来源的挂钩(ADR-0028 第 12 节;MCP 的钩子经它挂上来)

    @Test("主 Agent:每轮开头调一次,调的时候内建的都已注册(它排在后面)")
    func mountHooksOnMain() async {
        let seen = Notes()
        let model = LedgerScriptedModel([AssistantMessage(text: "一"), AssistantMessage(text: "二")])
        let main = MainAgentRunner(model: model, tools: LedgerQuickTools(), status: LedgerSilentPanel(), feed: ChatFeed(),
                                   mountHooks: { events in
                                       seen.note(events.hookNames(for: PlanCalls.self).joined(separator: ","))
                                       events.on("外部") { (_: TextDelta) in }
                                   })
        await main.run(typed: "第一句")
        await main.run(typed: "第二句")
        // 两轮各调一次;每次调用规则(最后注册的内建)都已经在
        #expect(seen.all == ["空转识别,调用规则", "空转识别,调用规则"])
        #expect(main.events.hookNames(for: TextDelta.self) == ["主 Agent 运行器", "外部", "外部"])
    }

    @Test("干活 Agent:每件任务开工时调一次,调的时候内建的都已注册;实例随任务销毁")
    func mountHooksOnWorker() async {
        let seen = Notes()
        let runner = WorkerAgentRunner(profile: .rewrite, occupancy: ScreenOccupancy(), model: ControlledModel([ControlledModel.say("好了")]),
                                       tools: FakeWorkerTools(), sensors: nil, approvals: TaskCardApprover(),
                                       permissions: PermissionState(), frontmostBundleID: { nil }, landing: { $0 },
                                       mountHooks: { events in
                                           seen.note(events.hookNames(for: PlanCalls.self).joined(separator: ","))
                                       })
        for id in ["t-1", "t-2"] {
            _ = await runner.run(WorkerTask(taskID: id, kind: "rewrite", instruction: "改得正式些", triggerSeq: 1, rootSeq: 1)) { _ in }
        }
        #expect(seen.all == ["空转识别,调用规则", "空转识别,调用规则"])
    }
}
