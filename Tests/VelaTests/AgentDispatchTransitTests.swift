import AgentCore
import EventCore
import Foundation
import TaskBoard
import Testing
import TestTempRoot
@testable import Session
@testable import Vela

/// 派活的几处收尾(ADR-0044):捎话查过路由、还没发出时路由换了;主 Agent 停早已结束的;重启后派活方停重启前派的下级
@MainActor
@Suite("干活 Agent 派活:路由、停止回话与重启后的下级", .timeLimit(.minutes(1)))
struct AgentDispatchTransitTests {
    private func say(_ text: String) -> AgentCore.AssistantMessage { DispatchRig.say(text) }

    private func send(_ instruction: String) -> AgentCore.AssistantMessage { DispatchRig.send("rewrite", instruction) }

    private func toolCall(_ name: String, _ args: [String: String]) -> ToolCall { ToolCall(id: "n", name: name, args: args) }

    @Test("捎话查过路由、发出前路由表换了:不留「在路上」,发的一方读到没发出去", arguments: ["t1", "c2"])
    func routeSwappedBeforeEmit(sender: String) async throws {
        let model = TaskScriptModel()
        model.script("t1", [send("甲"), send("乙"), say("不该到")], holding: [3])
        model.script("c1", [say("不该到")], holding: [1])
        model.script("c2", [say("不该到")], holding: [1])
        let rig = try await DispatchRig.make(model)
        let pool = rig.rig.pool
        await rig.dispatch("t1")
        try await rig.until { model.requests("t1").count == 3 && model.requests("c1").count == 1 && model.requests("c2").count == 1 }
        var table = BuiltinRoutes.table
        table.routes.removeAll { $0.from == "task.rewrite.notice" }
        let hub = rig.rig.hub
        pool.beforeNoticeEmit = { await hub.install(table) }
        let result = await pool.perform(toolCall("dispatch_task", ["task_id": "c1", "notice": "再改改"]), by: sender)
        #expect(!result.ok)
        #expect(pool.delegations.noticesInTransit["c1"] == nil && pool.delegations.peerNoticesInTransit["c1"] == nil)
        await hub.install(BuiltinRoutes.table)
        pool.stopFromCard(taskID: "t1")
        try await rig.until { rig.column("t1") == .stopped }
    }

    @Test("主 Agent 停一件早已结束、下面还在跑的:读到停了几件,不是「停止没送到」")
    func mainStopsEndedParent() async throws {
        let model = TaskScriptModel()
        model.script("t1", [send("甲"), send("乙"), nil])
        model.script("c1", [say("不该到")], holding: [1])
        model.script("c2", [say("不该到")], holding: [1])
        let rig = try await DispatchRig.make(model)
        await rig.dispatch("t1")
        try await rig.done("t1")
        try await rig.until { model.requests("c1").count == 1 && model.requests("c2").count == 1 }
        await rig.rig.hub.receive(SourceEvent(id: "s", type: "task.desktop.stop", subject: "t1"), from: "main")
        try await rig.until { rig.column("c1") == .stopped && rig.column("c2") == .stopped && !rig.events("task.undelivered").isEmpty }
        let event = try #require(rig.events("task.undelivered").first)
        let read = try #require(MainAgentPort.result(type: event.type, subject: event.subject, summary: event.summary,
                                                     MainAgentPort.fields(event.body)))
        #expect(read.0 == "任务 t1 早已结束,它派出的已停" && read.1.contains("停掉了它派出的还没做完的 2 件"), "\(read)")
        #expect(event.summary == "任务早已结束,停掉了它派出的 2 件" && ResultAddress(event.body) == nil)
    }

    @Test("重启后派活方用 stop_task 停得到重启前派的下级;上级、同级、别家的仍拒")
    func stopTaskAfterRestart() async throws {
        let database = TestTempRoot.url.appendingPathComponent("transit-\(UUID().uuidString).sqlite")
        let root = TestTempRoot.url.appendingPathComponent("transit-\(UUID().uuidString)")
        let first = TaskScriptModel()
        first.script("t1", [send("甲"), send("乙"), say("等它"), say("收口")])
        first.script("t2", [say("别家")])
        first.script("c1", [say("第一版")])
        first.script("c2", [say("第一版")])
        let before = try await DispatchRig.make(first, store: try EventStore(url: database), sessions: try DispatchRig.freshSessions(root))
        await before.dispatch("t2")
        try await before.done("t2")
        await before.dispatch("t1")
        for id in ["t1", "c1", "c2"] { try await before.done(id) }
        await before.rig.pool.drainEmits()
        let model = TaskScriptModel()
        model.script("t1", [DispatchRig.call("dispatch_task", ["task_id": "c1", "notice": "再改改"]), say("不该到")], holding: [2])
        model.script("c1", [say("不该到")], holding: [1])
        let store = try EventStore(url: database)
        let rig = try await DispatchRig.make(model, store: store, boundary: store.startupBoundary,
                                             sessions: try DispatchRig.freshSessions(root))
        let pool = rig.rig.pool
        await rig.rig.hub.receive(SourceEvent(id: "m", type: "task.desktop.notice", subject: "t1",
                                              body: .object(["text": .string("接着做")])), from: "main")
        try await rig.until { model.requests("c1").count == 1 && model.requests("t1").count == 2 }
        for (sender, target) in [("c1", "t1"), ("c1", "c2"), ("t1", "t2"), ("t1", "t1")] {
            let refused = await pool.perform(toolCall("stop_task", ["task_id": target]), by: sender)
            #expect(!refused.ok && refused.detail.contains("只能停自己派出的"), "\(sender) → \(target):\(refused.detail)")
        }
        let stopped = await pool.perform(toolCall("stop_task", ["task_id": "c1"]), by: "t1")
        #expect(stopped.ok, "\(stopped.detail)")
        try await rig.until { rig.column("c1") == .stopped }
        pool.stopFromCard(taskID: "t1")
        try await rig.until { rig.column("t1") == .stopped }
    }

    @Test("停整棵时看板只问一次")
    func boardReadOnce() async throws {
        let model = TaskScriptModel()
        model.script("t1", [send("甲"), send("乙"), say("不该到")], holding: [3])
        model.script("c1", [say("不该到")], holding: [1])
        model.script("c2", [say("不该到")], holding: [1])
        let rig = try await DispatchRig.make(model)
        let pool = rig.rig.pool
        await rig.dispatch("t1")
        try await rig.until { model.requests("t1").count == 3 && model.requests("c1").count == 1 && model.requests("c2").count == 1 }
        var reads = 0
        let recorded = pool.recordedChildren
        pool.recordedChildren = {
            reads += 1
            return recorded()
        }
        pool.stopFromCard(taskID: "t1")
        #expect(reads == 1)
        try await rig.until { rig.column("t1") == .stopped }
    }
}
