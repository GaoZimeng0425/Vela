import Foundation
import Testing
import AgentCore
@testable import Session

/// 干活 Agent 的一次运行(ADR-0024 4.2):假模型 / 假工具,断言进度、结果、会话记录。
@MainActor
@Suite("WorkerAgentRunner", .timeLimit(.minutes(1)))
struct WorkerAgentRunnerTests {
    private let task = WorkerTask(taskID: "t-1", kind: "desktop", instruction: "打开备忘录新建一条", triggerSeq: 7, rootSeq: 3)

    private func tempJournal() -> SessionJournal {
        SessionJournal(directory: FileManager.default.temporaryDirectory.appendingPathComponent("vela-worker-\(UUID().uuidString)"))
    }

    private func runner(_ model: ControlledModel, tools: FakeWorkerTools = FakeWorkerTools(), profile: AgentProfile = .desktop,
                        approvals: TaskCardApprover = TaskCardApprover(), journal: SessionJournal? = nil,
                        maxSteps: Int = 30) -> WorkerAgentRunner {
        WorkerAgentRunner(profile: profile, model: model, tools: tools, sensors: BlankScreenSensor(), approvals: approvals,
                          frontmostBundleID: { nil }, landing: { $0 }, journal: journal, modelName: "m", maxSteps: maxSteps)
    }

    /// 进度收集
    final class ProgressLog {
        var all: [WorkerTaskProgress] = []
    }

    @Test("一次运行:开工 → 每步一条进度 → 交结论;账上第一条是任务说明;会话记录种类是 task,开场与收尾带任务信息")
    func completes() async throws {
        let journal = tempJournal()
        defer { try? FileManager.default.removeItem(at: journal.directory) }
        let model = ControlledModel([ControlledModel.call("click", id: "c1"), ControlledModel.say("已新建一条备忘录")])
        let tools = FakeWorkerTools()
        let log = ProgressLog()
        let result = await runner(model, tools: tools, journal: journal)
            .run(task, inbox: AgentInbox()) { log.all.append($0) }
        #expect(result.outcome == .completed(conclusion: "已新建一条备忘录"))
        #expect(log.all == [.started(journalID: result.journalID), .step(tool: "click", note: "click 完成", callID: "c1")])
        #expect(result.journalID != nil)
        #expect(tools.executed == ["click"])
        guard case .user(let first)? = model.requests.first?.items.first else { Issue.record("第一条不是任务说明"); return }
        #expect(first == "〔任务 t-1 · desktop〕\n打开备忘录新建一条")
        let journalID = try #require(result.journalID)
        let lines = try SessionJournal.readLines(journal.fileURL(for: journalID))
        guard case .sessionStart(let start)? = lines.first?.entry, case .sessionEnd(let end)? = lines.last?.entry else {
            Issue.record("缺开场或收尾行"); return
        }
        #expect(start.kind == .task)
        #expect(start.taskRun == .init(taskID: "t-1", profile: "desktop", triggerSeq: 7, rootSeq: 3))
        #expect(end.outcome == .done)
        #expect(end.taskRun == .init(result: "completed", conclusion: "已新建一条备忘录"))
    }

    @Test("排队时附上的捎话:开工后第一个步边界就读到,结果里计读到 1 条")
    func noticeBeforeStart() async {
        let model = ControlledModel([ControlledModel.say("好")])
        let inbox = AgentInbox()
        inbox.steer(WorkerAgentRunner.noticeMessage(id: "event:9", text: "顺便置顶"))
        let result = await runner(model).run(task, inbox: inbox) { _ in }
        #expect(model.requests.count == 1)
        let texts = model.requests[0].items.compactMap { item -> String? in if case .user(let t) = item { t } else { nil } }
        #expect(texts.last == "〔主 Agent 捎话〕\n顺便置顶")
        #expect(result.noticesRead == 1)
        #expect(result.noticesUnread == 0)
    }

    @Test("运行中捎话:模型回话中到的话,下一步就带上,已走的步骤不作废")
    func noticeWhileRunning() async {
        let model = ControlledModel([ControlledModel.call("click"), ControlledModel.say("改好了")], holding: [1])
        let tools = FakeWorkerTools()
        let inbox = AgentInbox()
        let run = Task { await runner(model, tools: tools).run(task, inbox: inbox) { _ in } }
        await model.waitForRequests(1)
        inbox.steer(WorkerAgentRunner.noticeMessage(id: "event:11", text: "换成红色"))
        model.release(1)
        let result = await run.value
        #expect(tools.executed == ["click"])  // 第一步照做
        #expect(model.requests.count == 2)
        let second = model.requests[1].items.compactMap { item -> String? in if case .user(let t) = item { t } else { nil } }
        #expect(second.last == "〔主 Agent 捎话〕\n换成红色")
        #expect(result.noticesRead == 1)
    }

    @Test("收尾时还在格里的捎话:计没读几条,原文记进收尾行")
    func unreadNoticeCounted() async throws {
        let journal = tempJournal()
        defer { try? FileManager.default.removeItem(at: journal.directory) }
        let model = ControlledModel([ControlledModel.say("完成")], holding: [1])
        let inbox = AgentInbox()
        let run = Task { await runner(model, journal: journal, maxSteps: 1).run(task, inbox: inbox) { _ in } }
        await model.waitForRequests(1)
        inbox.steer(WorkerAgentRunner.noticeMessage(id: "event:12", text: "来不及读的话"))
        model.release(1)
        let result = await run.value
        // 最后一步模型已收口:插队格里的话由运行器清点,不再开一步
        #expect(result.noticesUnread == 1)
        let lines = try SessionJournal.readLines(journal.fileURL(for: try #require(result.journalID)))
        guard case .sessionEnd(let end)? = lines.last?.entry else { Issue.record("缺收尾"); return }
        #expect(end.taskRun?.unreadNotices == ["〔主 Agent 捎话〕\n来不及读的话"])
    }

    @Test("停止:取消运行 → 交「已停止」;之后插队格已关")
    func stopped() async {
        let model = ControlledModel([ControlledModel.call("click")], holding: [1])
        let inbox = AgentInbox()
        let run = Task { await runner(model).run(task, inbox: inbox) { _ in } }
        await model.waitForRequests(1)
        run.cancel()
        let result = await run.value
        #expect(result.outcome == .failed(.stopped, detail: nil))
        #expect(!inbox.steer(InboxMessage(id: "x", text: "晚了")))
    }

    @Test("步数用尽:交「步数用尽」的失败")
    func stepsExhausted() async {
        let model = ControlledModel([ControlledModel.call("click")])
        let result = await runner(model, maxSteps: 2).run(task, inbox: AgentInbox()) { _ in }
        guard case .failed(.stepsExhausted, _) = result.outcome else { Issue.record("\(result.outcome)"); return }
    }

    @Test("放行:挂在任务卡上,进出「等放行」各一条进度;放行后接着做")
    func approvalOnCard() async {
        let approvals = TaskCardApprover()
        let model = ControlledModel([ControlledModel.call("run_script", ["command": "ls"], id: "c1"), ControlledModel.say("列好了")])
        let log = ProgressLog()
        let run = Task { await runner(model, approvals: approvals).run(task, inbox: AgentInbox()) { log.all.append($0) } }
        await firstValue(of: approvals.$pending) { $0.map(\.taskID) == ["t-1"] }
        approvals.decide(taskID: "t-1", approved: true)
        let result = await run.value
        #expect(result.outcome == .completed(conclusion: "列好了"))
        #expect(log.all == [.started(journalID: nil), .approvalPending, .approvalSettled,
                            .step(tool: "run_script", note: "run_script 完成", callID: "c1")])
    }

    @Test("放行被拒或等过时限:交「放行被拒」的失败")
    func approvalTimeout() async {
        let approvals = TaskCardApprover(timeout: .milliseconds(30))
        let model = ControlledModel([ControlledModel.call("run_script", ["command": "ls"])])
        let result = await runner(model, approvals: approvals).run(task, inbox: AgentInbox()) { _ in }
        guard case .failed(.approvalDenied, _) = result.outcome else { Issue.record("\(result.outcome)"); return }
        #expect(approvals.pending.isEmpty)
    }

    @Test("改写 profile:只给 type_text、不看屏幕")
    func rewriteProfile() async {
        let model = ControlledModel([ControlledModel.call("type_text", ["text": "新文字"]), ControlledModel.say("已改写选中的文字")])
        let tools = FakeWorkerTools()
        let rewriteTask = WorkerTask(taskID: "t-2", kind: "rewrite", instruction: "改得正式些", triggerSeq: 1, rootSeq: 1)
        let result = await runner(model, tools: tools, profile: .rewrite).run(rewriteTask, inbox: AgentInbox()) { _ in }
        #expect(result.outcome == .completed(conclusion: "已改写选中的文字"))
        #expect(model.requests.allSatisfy { $0.tools.map(\.name) == ["type_text"] })
        #expect(model.requests.allSatisfy { request in
            !request.items.contains { if case .observation = $0 { true } else { false } }
        })
        #expect(model.requests[0].system == AgentProfile.rewrite.systemPrompt)
    }

    @Test("停止路径也清掉「等过时限」的记号,不留给同号的下一次")
    func stopClearsTimedOut() async {
        let approvals = TaskCardApprover(timeout: .milliseconds(10))
        // 同号任务上一次放行等过时限,记号没被取走
        #expect(await approvals.approver(for: "t-1").approve(reason: "r") == false)
        // 挂在模型那一步上停:不让这次运行走到放行、和 10ms 的放行时限赛跑
        let model = ControlledModel([ControlledModel.call("run_script", ["command": "ls"])], holding: [1])
        let run = Task { await runner(model, approvals: approvals).run(task, inbox: AgentInbox()) { _ in } }
        await model.waitForRequests(1)
        run.cancel()
        let result = await run.value
        #expect(result.outcome == .failed(.stopped, detail: nil))
        #expect(!approvals.takeTimedOut(taskID: "t-1"))
    }
}
