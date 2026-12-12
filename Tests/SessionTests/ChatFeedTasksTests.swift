import Foundation
import Testing
import AgentCore
@testable import Session

/// 消息列表的任务卡与来源标签(ADR-0024 4.7 第 2 条)
@MainActor
@Suite("ChatFeed 任务卡与来源标签")
struct ChatFeedTasksTests {
    private func dispatchCall(_ id: String) -> AssistantMessage {
        AssistantMessage(text: "", calls: [ToolCall(id: id, name: TaskDispatchReceipt.toolName, args: ["kind": "desktop"])])
    }

    private func appended(_ item: ConversationItem, seq: Int) -> LoopEvent {
        .appended(LedgerEntry(seq: seq, kind: .item(item, .append)))
    }

    @Test("派活的工具结果把那一行换成任务卡;卡的数据跟着转交来的状态走")
    func dispatchBecomesCard() {
        let feed = ChatFeed()
        feed.startTurn("帮我建个备忘录", source: .voice)
        feed.handle(appended(.assistant(dispatchCall("c1")), seq: 1))
        feed.handle(appended(.toolResult(callID: "c1", name: TaskDispatchReceipt.toolName,
                                         result: .success(TaskDispatchReceipt.render(taskID: "t-7", kind: "desktop", note: "结果回来会叫醒你"))),
                             seq: 2))
        #expect(feed.messages.last?.kind == .task(taskID: "t-7"))
        #expect(!feed.messages.contains { if case .tool = $0.kind { true } else { false } })
        feed.updateTask(.init(taskID: "t-7", kind: "desktop", instruction: "新建备忘录", stage: .running, worker: "desktop"))
        #expect(feed.tasks["t-7"]?.stage == .running)
    }

    @Test("派活失败(没有这种活):照常显示失败的工具行,不出卡")
    func failedDispatchStaysTool() {
        let feed = ChatFeed()
        feed.handle(appended(.assistant(dispatchCall("c1")), seq: 1))
        feed.handle(appended(.toolResult(callID: "c1", name: TaskDispatchReceipt.toolName, result: .failure("没有 research 这种活")),
                             seq: 2))
        guard case .tool(_, _, _, .failed)? = feed.messages.last?.kind else { Issue.record("应是失败的工具行"); return }
    }

    @Test("回填:按任务号把派活的工具结果对上卡,卡在原位")
    func seedPlacesCard() {
        let feed = ChatFeed()
        let conversation = Conversation(items: [
            .user("用户说:「建个备忘录」"),
            .assistant(dispatchCall("c1")),
            .toolResult(callID: "c1", name: TaskDispatchReceipt.toolName, result: .success(TaskDispatchReceipt.render(taskID: "t-1", kind: "desktop"))),
            .assistant(AssistantMessage(text: "派出去了", calls: [])),
        ])
        feed.seed(conversation)
        #expect(feed.messages.map(\.kind) == [.user("建个备忘录", .voice), .task(taskID: "t-1"), .assistant("派出去了")])
    }

    @Test("事件来源标签:Webhook、定时、任务结果出一行标签;语音 / 打字的带标签条目按用户的话显示")
    func eventLabels() {
        let feed = ChatFeed()
        feed.seed(Conversation(items: [
            .user(EventInputLabel.render(source: .webhook, title: "GitHub:新 issue", body: "{...}")),
            .user(EventInputLabel.render(source: .task, title: "t-1 完成", body: "结论:建好了")),
            .user(EventInputLabel.render(source: .text, title: "打字", body: "你好")),
        ]))
        #expect(feed.messages.map(\.kind) == [
            .eventLabel("GitHub:新 issue", .webhook), .eventLabel("t-1 完成", .task), .user("你好", .text),
        ])
    }

    @Test("标签与回执的写法认得回来;不是这种写法的认不出")
    func roundTrips() {
        let label = EventInputLabel.parse(EventInputLabel.render(source: .schedule, title: "每天 9 点", body: "第一行\n第二行"))
        #expect(label?.source == .schedule)
        #expect(label?.title == "每天 9 点")
        #expect(label?.body == "第一行\n第二行")
        #expect(EventInputLabel.parse("〔已省略〕") == nil)
        #expect(EventInputLabel.parse("〔未知来源 · x〕") == nil)
        #expect(TaskDispatchReceipt.taskID(in: TaskDispatchReceipt.render(taskID: "t-42", kind: "rewrite")) == "t-42")
        #expect(TaskDispatchReceipt.taskID(in: "已完成") == nil)
    }

    @Test("干活 Agent 的会话记录按步读出工具结果全文,与卡上的步骤一一对应")
    func stepResultsFromJournal() async throws {
        let journal = SessionJournal(directory: FileManager.default.temporaryDirectory
            .appendingPathComponent("vela-steps-\(UUID().uuidString)"))
        let model = ControlledModel([ControlledModel.call("click"), ControlledModel.call("type_text"), ControlledModel.say("好了")])
        var steps: [WorkerTaskProgress] = []
        let runner = WorkerAgentRunner(profile: .desktop, model: model, tools: FakeWorkerTools(), sensors: BlankScreenSensor(),
                                       approvals: TaskCardApprover(), journal: journal)
        let result = await runner.run(WorkerTask(taskID: "t-1", kind: "desktop", instruction: "x", triggerSeq: 1, rootSeq: 1),
                                      inbox: AgentInbox()) { if case .step = $0 { steps.append($0) } }
        let details = try journal.taskRunStepResults(try #require(result.journalID))
        #expect(details.count == steps.count)
        #expect(details.map(\.detail) == ["click 完成\n第二行不进进度", "type_text 完成\n第二行不进进度"])
    }
}
