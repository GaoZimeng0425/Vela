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
@Suite("干活 Agent 派活:路由、停止回话与重启后的下级", .timeLimit(.minutes(5)))
struct AgentDispatchTransitTests {
    private func say(_ text: String) -> AgentCore.AssistantMessage { DispatchRig.say(text) }

    private func send(_ instruction: String) -> AgentCore.AssistantMessage { DispatchRig.send("writer", instruction) }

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
        var table = BuiltinRoutes.testTable
        table.routes.removeAll { $0.from == "task.writer.notice" }
        let hub = rig.rig.hub
        pool.beforeNoticeEmit = { await hub.install(table) }
        let result = await pool.perform(toolCall("dispatch_task", ["task_id": "c1", "notice": "再改改"]), by: sender)
        #expect(!result.ok)
        #expect(pool.delegations.noticesInTransit["c1"] == nil && pool.delegations.peerNoticesInTransit["c1"] == nil)
        await hub.install(BuiltinRoutes.testTable)
        pool.stopFromCard(taskID: "t1")
        try await rig.until { rig.column("t1") == .stopped }
    }

    /// 交给 hub 之前把这几条路由抽掉,之后 (`restored`) 装回去
    private func swap(_ rig: DispatchRig, on type: String, restored: Bool, drop: @escaping @Sendable (Route) -> Bool) {
        var table = BuiltinRoutes.testTable
        table.routes.removeAll(where: drop)
        let hub = rig.rig.hub
        rig.rig.pool.routeProbe = { emitted, sent in
            guard emitted == type, !sent || restored else { return }
            await hub.install(sent ? BuiltinRoutes.testTable : table)
        }
    }

    @Test("派活查过路由、发出前路由表换了:派活方读到没派出去、不等,卡走到已停止", arguments: [true, false])
    func dispatchSwapped(restored: Bool) async throws {
        let model = TaskScriptModel()
        model.script("t1", [send("甲"), say("收口")])
        let rig = try await DispatchRig.make(model)
        swap(rig, on: "task.writer", restored: restored) { $0.from == "task.writer" }
        await rig.dispatch("t1")
        try await rig.done("t1")
        #expect(model.results("t1").last?.ok == false, "\(model.results("t1"))")
        #expect(rig.column("c1") == .stopped && rig.column("t1") == .completed)
        #expect(rig.rig.pool.delegations.children["t1", default: []].isEmpty)
    }

    @Test("结果交给 hub 的那一下路由换掉、随即换回:派活方照样读到,不一直等")
    func resultSwapped() async throws {
        let model = TaskScriptModel()
        model.script("t1", [send("甲"), say("等它"), say("收口")])
        model.script("c1", [say("下级的结论")])
        let rig = try await DispatchRig.make(model)
        swap(rig, on: "task.completed", restored: true) { $0.from == "task.completed" && $0.to == "writer" }
        await rig.dispatch("t1", kind: "writer")
        try await rig.done("t1")
        #expect(model.requests("t1").contains { "\($0.items)".contains("下级的结论") })
    }

    @Test("stop_task 查过路由、发出前路由表换了:回没发出去,下级照跑")
    func stopTaskSwapped() async throws {
        let model = TaskScriptModel()
        model.script("t1", [send("甲"), say("不该到")], holding: [2])
        model.script("c1", [say("不该到")], holding: [1])
        let rig = try await DispatchRig.make(model)
        let pool = rig.rig.pool
        await rig.dispatch("t1")
        try await rig.until { model.requests("t1").count == 2 && model.requests("c1").count == 1 }
        swap(rig, on: "task.writer.stop", restored: true) { $0.from == "task.writer.stop" }
        let result = await pool.perform(toolCall("stop_task", ["task_id": "c1"]), by: "t1")
        #expect(!result.ok, "\(result.detail)")
        #expect(pool.delegations.marks["c1"]?.stoppedByParent != true && rig.column("c1") == .running)
        pool.stopFromCard(taskID: "t1")
        try await rig.until { rig.column("t1") == .stopped }
    }

    @Test("主 Agent 派活、停任务时路由表里已经没有这条:读到没发出去,派的那张卡走到已停止")
    func mainRouteGone() async throws {
        let mainModel = WorkerAgentPoolTests.Model([MainAgentNodeTests.dispatch("desktop", "甲"),
                                                    MainAgentNodeTests.dispatch("desktop", "乙"),
                                                    MainAgentNodeTests.call("stop_task", ["task_id": "t-2"]),
                                                    say("好")], holding: [2, 3])
        let worker = WorkerAgentPoolTests.Model([say("不该到")], holding: [1])
        let rig = await MainAgentNodeTests().makeRig(main: mainModel, worker: worker)
        var table = BuiltinRoutes.testTable
        table.routes.removeAll { $0.from == "task.desktop" }
        await rig.hub.install(table)
        await MainAgentNodeTests().type(rig.hub, "做两件")
        try await rig.until { mainModel.requests.count == 2 }
        await rig.hub.install(BuiltinRoutes.testTable)
        mainModel.release(2)
        try await rig.until { mainModel.requests.count == 3 }
        table = BuiltinRoutes.testTable
        table.routes.removeAll { $0.from == "task.desktop.stop" }
        await rig.hub.install(table)
        mainModel.release(3)
        try await rig.until { mainModel.requests.count == 4 }
        let results = mainModel.requests[3].items.compactMap { item -> ToolResult? in
            if case .toolResult(_, _, let result) = item { result } else { nil }
        }
        #expect(results.map(\.ok) == [false, true, false], "\(results.map(\.detail))")
        try await rig.until { rig.board.card(taskID: "t-1")?.column == .stopped }
    }

    @Test("停止到的时候被停的那件正在收尾:回给主 Agent 的照样是停了下面几件")
    func stopWhileFinishing() async throws {
        let model = TaskScriptModel()
        model.script("t1", [send("甲"), nil])
        model.script("c1", [say("不该到")], holding: [1])
        let latch = DispatchLatch()
        let rig = try await DispatchRig.make(model, afterRunReturned: { if $0 == "t1" { await latch.wait() } })
        latch.onArrive = { [signal = rig.rig.signal] in signal.fire() }
        await rig.dispatch("t1")
        try await rig.until { latch.arrived && model.requests("c1").count == 1 }
        await rig.rig.hub.receive(SourceEvent(id: "s", type: "task.desktop.stop", subject: "t1"), from: "main")
        try await rig.until { rig.column("c1") == .stopped }
        latch.open()
        try await rig.until { !rig.events("task.undelivered").isEmpty }
        #expect(rig.events("task.undelivered").first?.summary == "任务早已结束,停掉了它派出的 1 件")
    }

    @Test("停止不用回「没送到」时,停了几件的记录不留", arguments: [true, false])
    func stoppedCountDropped(running: Bool) async throws {
        let model = TaskScriptModel()
        model.script("t1", [send("甲"), say("等它")], holding: running ? [2] : [])
        model.script("c1", [say("不该到")], holding: [1])
        let rig = try await DispatchRig.make(model)
        await rig.dispatch("t1")
        try await rig.until { model.requests("t1").count == 2 && model.requests("c1").count == 1 }
        if !running { try await rig.until { rig.rig.pool.suspended["t1"] != nil } }
        await rig.rig.hub.receive(SourceEvent(id: "s", type: "task.desktop.stop", subject: "t1"), from: "main")
        try await rig.done("t1")
        try await rig.done("c1")
        #expect(rig.rig.pool.delegations.stoppedBelow.isEmpty)
    }

    @Test("停了几件只数真的停下的:早做完、只是有话在路上的不数")
    func countsOnlyHalted() async throws {
        let model = TaskScriptModel()
        model.script("t1", [send("甲"), send("乙"), nil])
        model.script("c1", [say("第一版")])
        model.script("c2", [say("不该到")], holding: [1])
        let rig = try await DispatchRig.make(model)
        await rig.dispatch("t1")
        try await rig.done("t1")
        try await rig.done("c1")
        try await rig.until { model.requests("c2").count == 1 }
        rig.rig.pool.delegations.peerNoticesInTransit["c1"] = 1
        await rig.rig.hub.receive(SourceEvent(id: "s", type: "task.desktop.stop", subject: "t1"), from: "main")
        try await rig.until { !rig.events("task.undelivered").isEmpty }
        #expect(rig.events("task.undelivered").first?.summary == "任务早已结束,停掉了它派出的 1 件")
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
        await rig.rig.pool.drainEmits()
        try await rig.until { rig.rig.board.card(taskID: "t1")?.handlings.last?.action == .undelivered }
        let card = PhoneTaskSource.contractCard(try #require(rig.rig.board.card(taskID: "t1")))
        #expect(card.handlings.last?.text == "它早已结束,停掉了它派出的 2 件")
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
