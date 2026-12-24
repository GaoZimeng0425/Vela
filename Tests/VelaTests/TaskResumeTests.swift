import AgentCore
import EventCore
import Foundation
import Session
import TaskBoard
import Testing
import TestTempRoot
import TestWaits
@testable import Vela

/// 结束的任务收到捎话:打开原来的会话再开一轮(ADR-0042)
@MainActor
@Suite("任务接着做", .timeLimit(.minutes(1)))
struct TaskResumeTests {
    typealias Model = WorkerAgentPoolTests.Model
    typealias Rig = WorkerAgentPoolTests.Rig

    private let base = WorkerAgentPoolTests()

    private func persisted(_ directory: URL? = nil) throws -> AgentSessions {
        let root = directory ?? TestTempRoot.url.appendingPathComponent("task-resume-\(UUID().uuidString)")
        return try AgentSessions(root: root, warnings: { _ in })
    }

    private func say(_ text: String) -> AgentCore.AssistantMessage { WorkerAgentPoolTests.say(text) }

    private func dispatch(_ rig: Rig, _ taskID: String, _ instruction: String = "打开备忘录") async {
        await rig.hub.receive(SourceEvent(id: "d-\(taskID)", type: "task.desktop", subject: taskID,
                                          body: .object(["instruction": .string(instruction)])), from: "main")
    }

    private func send(_ rig: Rig, _ type: String, _ taskID: String, _ text: String = "") async {
        await rig.hub.receive(SourceEvent(id: UUID().uuidString, type: type, subject: taskID,
                                          body: .object(["text": .string(text)])), from: "main")
    }

    private func notice(_ rig: Rig, _ taskID: String, _ text: String) async {
        await send(rig, "task.desktop.notice", taskID, text)
    }

    private func events(_ rig: Rig) -> [SubscriberEvent] {
        (try? rig.store.events(in: 0...Int.max).events) ?? []
    }

    private func undelivered(_ rig: Rig) -> [String] {
        events(rig).filter { $0.type == "task.undelivered" }.map(\.summary)
    }

    private func finished(_ rig: Rig, _ taskID: String, round: Int) async throws {
        try await rig.until {
            rig.board.card(taskID: taskID).map { $0.round == round && $0.column.isFinished } ?? false
        }
        await rig.pool.drainEmits()
    }

    @Test("做完的任务收到捎话:带着上一轮的历史再开一轮,同一张卡标第 2 轮,结果不被去重")
    func resumeCompleted() async throws {
        let model = Model([WorkerAgentPoolTests.click, say("第一轮好了"), say("第二轮好了")])
        let rig = await base.makeRig(model, sessions: try persisted())
        await dispatch(rig, "t1")
        try await finished(rig, "t1", round: 1)
        let journal = rig.board.card(taskID: "t1")?.journalID
        await notice(rig, "t1", "标题改一下")
        try await finished(rig, "t1", round: 2)

        let request = try #require(model.requests.last)
        let history = String(describing: request.items)
        #expect(history.contains("打开备忘录") && history.contains("第一轮好了"))
        #expect(model.lastUser(model.requests.count)?.contains("标题改一下") == true)
        let card = try #require(rig.board.card(taskID: "t1"))
        #expect(card.column == .completed && card.conclusion == "第二轮好了")
        #expect(card.journalID == journal)
        #expect(card.noticesRead == 1)
        #expect(rig.board.rejections.isEmpty)
        let results = events(rig).filter { $0.type == "task.completed" }
        #expect(results.count == 2)
        #expect(WorkerAgentPool.resultEvent("t1", result: WorkerTaskResult(outcome: .completed(conclusion: "x"), journalID: nil,
                                                                           noticesRead: 0, noticesUnread: 0)).id == "t1:completed")
        #expect(undelivered(rig).isEmpty)
    }

    @Test("被停的、失败的也能接着做")
    func resumeStopped() async throws {
        let model = Model([say("不会到"), say("接上了")], holding: [1])
        let rig = await base.makeRig(model, sessions: try persisted())
        await dispatch(rig, "t1")
        try await rig.until { model.requests.count == 1 }
        await send(rig, "task.desktop.stop", "t1")
        try await finished(rig, "t1", round: 1)
        #expect(rig.board.card(taskID: "t1")?.column == .stopped)
        await notice(rig, "t1", "接着做")
        try await finished(rig, "t1", round: 2)
        #expect(rig.board.card(taskID: "t1")?.column == .completed)
    }

    @Test("放行记忆每轮清空:上一轮放行过的命令,这一轮再跑还要问")
    func approvalsDoNotCarryOver() async throws {
        let script = AgentCore.AssistantMessage(text: "", calls: [ToolCall(id: "s", name: "run_script", args: ["command": "git status"])])
        let model = Model([script, say("一"), script, say("二")])
        let rig = await base.makeRig(model, sessions: try persisted())
        await dispatch(rig, "t1")
        for round in 1...2 {
            #expect(await TestWaits.untilOnMain { !rig.approvals.pending.isEmpty }, "第 \(round) 轮没弹卡")
            let card = try #require(rig.approvals.pending.first)
            rig.approvals.answer(requestID: card.requestID, decision: .allowed, from: .mac)
            try await finished(rig, "t1", round: round)
            if round == 1 { await notice(rig, "t1", "再看一次") }
        }
    }

    @Test("接不上的如实回「没送到」和原因:没开工过、种类没了、会话读不出、没这件任务")
    func cannotResume() async throws {
        // 会话不落盘:做完之后读不回来
        let model = Model([say("不会到"), say("好了")], holding: [1])
        let rig = await base.makeRig(model)
        await dispatch(rig, "t1")
        await dispatch(rig, "t2")
        try await rig.until { rig.pool.waitingTaskIDs == ["t2"] }
        await send(rig, "task.desktop.stop", "t2")
        model.release(1)
        try await finished(rig, "t1", round: 1)
        try await finished(rig, "t2", round: 1)
        await notice(rig, "t2", "开始吧")
        await notice(rig, "t1", "再改改")
        await notice(rig, "nope", "在吗")
        // 投递是异步的:前三句都回了话才撤运行器,不然它们到节点时看到的已经是「没有这种干活 Agent」
        try await rig.until { undelivered(rig).count == 3 }
        rig.pool.replaceRunners([])
        await notice(rig, "t1", "还在吗")
        try await rig.until { undelivered(rig).count == 4 }
        let reasons = undelivered(rig)
        #expect(reasons.contains { $0.contains("没开工过") })
        #expect(reasons.contains { $0.contains("读不出") })
        #expect(reasons.contains { $0.contains("没有这件任务") })
        #expect(reasons.contains { $0.contains("干活 Agent") })
        #expect(rig.board.card(taskID: "t1")?.round == 1)
    }

    @Test("接着做的轮与新任务一样排队:屏幕被占就等,等着时停掉不起运行、会话还在")
    func queuedRoundStops() async throws {
        let model = Model([say("一"), say("别的"), say("二")], holding: [2])
        let rig = await base.makeRig(model, sessions: try persisted())
        await dispatch(rig, "t1")
        try await finished(rig, "t1", round: 1)
        let journal = rig.board.card(taskID: "t1")?.journalID
        await dispatch(rig, "t2")
        try await rig.until { model.requests.count == 2 }
        await notice(rig, "t1", "再来")
        try await rig.until { rig.board.card(taskID: "t1")?.column == .dispatched }
        #expect(rig.pool.waitingTaskIDs == ["t1"])
        await send(rig, "task.desktop.stop", "t1")
        try await finished(rig, "t1", round: 2)
        #expect(rig.board.card(taskID: "t1")?.column == .stopped)
        #expect(rig.board.card(taskID: "t1")?.journalID == journal)
        #expect(model.requests.count == 2)
        model.release(2)
        try await finished(rig, "t2", round: 1)
    }

    @Test("收尾那一小段里到的捎话:结果发出后接着开下一轮")
    func lateNoticeStartsNextRound() async throws {
        let model = Model([say("一"), say("二")])
        var rig: Rig?
        var sent = false
        rig = await base.makeRig(model, sessions: try persisted(), afterRunReturned: { _ in
            guard !sent, let rig else { return }
            sent = true
            await notice(rig, "t1", "慢了一步")
            _ = await TestWaits.untilOnMain { rig.nodes["desktop"]?.handledTypes.contains("task.desktop.notice") == true }
        })
        let ready = try #require(rig)
        await dispatch(ready, "t1")
        try await finished(ready, "t1", round: 2)
        #expect(ready.board.card(taskID: "t1")?.conclusion == "二")
        #expect(undelivered(ready).isEmpty)
    }

    @Test("重启后:上次做完的接得上;第二轮中途进程没了,卡进失败、还能再叫醒")
    func acrossRestarts() async throws {
        let directory = TestTempRoot.url.appendingPathComponent("task-resume-\(UUID().uuidString)")
        let database = TestTempRoot.url.appendingPathComponent("task-resume-\(UUID().uuidString).sqlite")
        let first = Model([say("一"), say("不会到")], holding: [2])
        let before = await base.makeRig(first, store: try EventStore(url: database), sessions: try persisted(directory))
        await dispatch(before, "t1")
        try await finished(before, "t1", round: 1)
        await notice(before, "t1", "再改改")
        try await before.until { first.requests.count == 2 }
        await before.pool.drainEmits()

        // 「上次进程」不收尾:同一个库、会话目录的一份拷贝起第二套(原目录还被第一套占着,拷贝等于进程没了之后剩下的盘)
        let copied = directory.appendingPathExtension("after-crash")
        try FileManager.default.copyItem(at: directory, to: copied)
        let store = try EventStore(url: database)
        let second = Model([say("三")])
        let after = await base.makeRig(second, store: store, boundary: store.startupBoundary, sessions: try persisted(copied))
        try await after.until { after.board.card(taskID: "t1")?.column == .failed }
        #expect(after.board.card(taskID: "t1")?.round == 2)
        #expect(after.board.card(taskID: "t1")?.failureReason == .processRestart)
        #expect(events(after).contains { $0.subject == "t1" && $0.type == "task.failed" })
        // 还能再叫醒:接同一场会话开第三轮
        await notice(after, "t1", "接着做")
        try await finished(after, "t1", round: 3)
        #expect(after.board.card(taskID: "t1")?.column == .completed)
        #expect(String(describing: try #require(second.requests.last).items).contains("打开备忘录"))
        first.release(2)
        await before.pool.drainEmits()
    }
}
