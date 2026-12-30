import AgentCore
import EventCore
import Foundation
import TaskBoard
import Testing
import TestTempRoot
@testable import Session
@testable import Vela

/// 整棵停过以后,棵里早先做完的那几件别的任务叫不起来(ADR-0044)
@MainActor
@Suite("干活 Agent 派活:停过的叫不起来", .timeLimit(.minutes(5)))
struct AgentDispatchHaltTests {
    enum Order: CaseIterable { case peerNoticeInTransit, peerCallsAfterStop, dispatcherCallsAfterStop }

    private let toC1 = ToolCall(id: "n", name: "dispatch_task", args: ["task_id": "c1", "notice": "再改改"])

    private func say(_ text: String) -> AgentCore.AssistantMessage { DispatchRig.say(text) }

    private func send(_ instruction: String) -> AgentCore.AssistantMessage { DispatchRig.send("rewrite", instruction) }

    /// t1 派 c1、c2:c1 做完了,c2 挂着,t1 停在读到 c1 结果之前的那次请求上
    private func family(_ model: TaskScriptModel) async throws -> DispatchRig {
        model.script("t1", [send("甲"), send("乙"), say("不该到")], holding: [3])
        model.script("c1", [say("第一版"), say("第二版")])
        model.script("c2", [DispatchRig.call("dispatch_task", ["task_id": "c1", "notice": "再改改"]), say("不该到")],
                     holding: [1, 2])
        let rig = try await DispatchRig.make(model)
        await rig.dispatch("t1")
        try await rig.done("c1")
        try await rig.until { model.requests("t1").count == 3 && model.requests("c2").count == 1 }
        try await rig.until { rig.rig.nodes["desktop"] != nil && rig.rig.pool.delegations.resultsInTransit["t1"] == nil }
        return rig
    }

    private func stopRoot(_ order: Order, _ model: TaskScriptModel) async throws -> DispatchRig {
        let rig = try await family(model)
        let pool = rig.rig.pool
        switch order {
        case .peerNoticeInTransit:
            await rig.rig.hub.disconnect("rewrite")
            model.release("c2", 1)
            try await rig.until { model.requests("c2").count == 2 }
            pool.stopFromCard(taskID: "t1")
            await rig.rig.hub.connect(WorkerAgentNode(id: "rewrite", pool: pool))
            try await rig.until { !rig.events("task.undelivered").isEmpty }
        case .peerCallsAfterStop, .dispatcherCallsAfterStop:
            pool.stopFromCard(taskID: "t1")
            let result = await pool.perform(toC1, by: order == .peerCallsAfterStop ? "c2" : "t1")
            #expect(!result.ok && result.detail.contains("被停掉了"), "\(result.detail)")
        }
        try await rig.done("t1")
        try await rig.done("c2")
        await pool.drainEmits()
        return rig
    }

    @Test("停根之后,做完的下级不被棵里的话叫起来;主 Agent 仍叫得起来", arguments: Order.allCases)
    func finishedChildStaysStopped(_ order: Order) async throws {
        let model = TaskScriptModel()
        let rig = try await stopRoot(order, model)
        #expect(model.requests("c1").count == 1 && rig.rig.board.card(taskID: "c1")?.round == 1)
        await rig.rig.hub.receive(SourceEvent(id: "m", type: "task.rewrite.notice", subject: "c1",
                                              body: .object(["text": .string("接着做")])), from: "main")
        try await rig.until { rig.rig.board.card(taskID: "c1")?.round == 2 && rig.column("c1") == .completed }
        await rig.rig.pool.drainEmits()
        let last = try #require(rig.upstream("c1").last)
        #expect(MainAgentPort.fields(last.body)["round"] == "2" && rig.column("t1") == .stopped)
        #expect(rig.rig.board.rejections.isEmpty, "\(rig.rig.board.rejections)")
    }

    @Test("停一件整棵早已结束的任务:下级不记停过,接着做时它照样叫得起下级", arguments: [true, false])
    func stoppingEndedTreeMarksNothing(_ byUser: Bool) async throws {
        let model = TaskScriptModel()
        model.script("t1", [send("甲"), say("等它"), say("收口"), DispatchRig.call("dispatch_task", ["task_id": "c1", "notice": "再改改"]), say("等它改"), say("又收口")])
        model.script("c1", [say("第一版"), say("第二版")])
        let rig = try await DispatchRig.make(model)
        await rig.dispatch("t1")
        try await rig.done("t1")
        await rig.rig.pool.drainEmits()
        if byUser {
            rig.rig.pool.stopFromCard(taskID: "t1")
        } else {
            await rig.rig.hub.receive(SourceEvent(id: "s", type: "task.desktop.stop", subject: "t1"), from: "main")
            try await rig.until { !rig.events("task.undelivered").isEmpty }
        }
        await rig.rig.hub.receive(SourceEvent(id: "m", type: "task.desktop.notice", subject: "t1",
                                              body: .object(["text": .string("接着做")])), from: "main")
        try await rig.until { rig.rig.board.card(taskID: "c1")?.round == 2 && rig.column("c1") == .completed }
        try await rig.until { rig.rig.board.card(taskID: "t1")?.round == 2 && rig.column("t1") == .completed }
        await rig.rig.pool.drainEmits()
        #expect(rig.rig.board.rejections.isEmpty, "\(rig.rig.board.rejections)")
    }

    @Test("下级在收尾、主 Agent 的话刚到就停根:不开第 2 轮")
    func closingChildNotRevived() async throws {
        let model = TaskScriptModel()
        model.script("t1", [send("甲"), say("等它")])
        model.script("c1", [say("第一版"), say("第二版")])
        let latch = DispatchLatch()
        let rig = try await DispatchRig.make(model, afterRunReturned: { taskID in
            if taskID == "c1" { await latch.wait() }
        })
        let signal = rig.rig.signal
        latch.onArrive = { signal.fire() }
        await rig.dispatch("t1")
        try await rig.until { latch.arrived && rig.rig.pool.suspended["t1"] != nil }
        await rig.rig.hub.receive(SourceEvent(id: "m", type: "task.rewrite.notice", subject: "c1",
                                              body: .object(["text": .string("接着做")])), from: "main")
        try await rig.until { rig.rig.nodes["rewrite"]?.handledTypes.contains("task.rewrite.notice") == true
            || !(rig.rig.pool.running["c1"]?.late.isEmpty ?? true)
        }
        rig.rig.pool.stopFromCard(taskID: "t1")
        latch.open()
        try await rig.done("t1")
        try await rig.done("c1")
        try await rig.until { !rig.events("task.undelivered").isEmpty }
        #expect(model.requests("c1").count == 1 && rig.rig.board.card(taskID: "c1")?.round == 1)
        #expect(rig.rig.board.rejections.isEmpty, "\(rig.rig.board.rejections)")
    }
}
