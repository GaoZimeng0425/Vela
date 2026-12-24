import AgentCore
import EventCore
import Foundation
import Session
import TaskBoard
import Testing
import TestTempRoot
@testable import Vela

/// 停一件连带停它派出的整棵;重启(ADR-0044)
@MainActor
@Suite("干活 Agent 派活:停止与重启", .timeLimit(.minutes(1)))
struct AgentDispatchStopTests {
    private func say(_ text: String) -> AgentCore.AssistantMessage { DispatchRig.say(text) }

    private func send(_ kind: String, _ instruction: String = "子任务") -> AgentCore.AssistantMessage { DispatchRig.send(kind, instruction) }

    /// t1 → c1 → c2,c2 挂着;t1、c1 都在等
    private func tree() -> TaskScriptModel {
        let model = TaskScriptModel()
        model.script("t1", [send("rewrite", "甲"), say("等它"), say("不该到")])
        model.script("c1", [send("rewrite", "乙"), say("等它"), say("不该到")])
        model.script("c2", [say("不该到")], holding: [1])
        return model
    }

    @Test("停等结果的任务(卡上、主 Agent):整棵停掉,各留记录;只有它自己那条说得上话", arguments: [true, false])
    func stopSuspendedTree(fromCard: Bool) async throws {
        let model = tree()
        let rig = try await DispatchRig.make(model)
        await rig.dispatch("t1")
        try await rig.until { model.requests("t1").count == 2 && model.requests("c1").count == 2 && model.requests("c2").count == 1 }
        if fromCard {
            rig.rig.pool.stopFromCard(taskID: "t1")
        } else {
            await rig.rig.hub.receive(SourceEvent(id: "s", type: "task.desktop.stop", subject: "t1"), from: "main")
        }
        for task in ["t1", "c1", "c2"] { try await rig.done(task) }
        #expect(["t1", "c1", "c2"].map(rig.column) == [.stopped, .stopped, .stopped])
        #expect(model.requests("t1").count == 2 && model.requests("c1").count == 2)
        #expect(rig.rig.board.rejections.isEmpty)
        let byUser = (rig.events("task.failed")).filter { event in
            if case .object(let body) = event.body { body["stoppedBy"] != nil } else { false }
        }
        #expect(byUser.map(\.subject) == (fromCard ? ["t1"] : []))
    }

    @Test("收尾的空当里来了停止:本该挂起的改交已停止,下级一起停", arguments: [true, false])
    func stopWhileClosing(fromCard: Bool) async throws {
        let model = TaskScriptModel()
        model.script("t1", [send("rewrite"), say("等它")])
        model.script("c1", [say("不该到")], holding: [1])
        let latch = DispatchLatch()
        let rig = try await DispatchRig.make(model, afterRunReturned: { taskID in
            if taskID == "t1" { await latch.wait() }
        })
        let signal = rig.rig.signal
        latch.onArrive = { signal.fire() }
        await rig.dispatch("t1")
        try await rig.until { latch.arrived }
        if fromCard {
            rig.rig.pool.stopFromCard(taskID: "t1")
        } else {
            await rig.rig.hub.receive(SourceEvent(id: "s", type: "task.desktop.stop", subject: "t1"), from: "main")
            try await rig.until { rig.rig.nodes["desktop"]?.handledTypes.contains("task.desktop.stop") == true }
        }
        latch.open()
        try await rig.done("t1")
        try await rig.done("c1")
        #expect(rig.column("t1") == .stopped && rig.column("c1") == .stopped && rig.rig.board.rejections.isEmpty)
    }

    @Test("续跑排在队里时停:交已停止,不再跑")
    func stopQueuedContinuation() async throws {
        let model = TaskScriptModel()
        model.script("t1", [send("desktop"), say("等它"), say("不该到")])
        model.script("t2", [say("好")], holding: [1])
        let rig = try await DispatchRig.make(model)
        model.script("c1", [say("子好了")], holding: [1])
        await rig.dispatch("t1")
        try await rig.until { model.requests("c1").count == 1 }
        await rig.dispatch("t2")
        try await rig.until { rig.rig.pool.waitingTaskIDs == ["t2"] }
        model.release("c1", 1)
        try await rig.until { model.requests("t2").count == 1 && rig.rig.pool.waitingTaskIDs == ["t1"] }
        rig.rig.pool.stopFromCard(taskID: "t1")
        try await rig.done("t1")
        model.release("t2", 1)
        try await rig.done("t2")
        #expect(rig.column("t1") == .stopped && model.requests("t1").count == 2)
    }

    @Test("派活事件还没送到就连带停了:到了也不开工")
    func stopBeforeChildArrives() async throws {
        let model = TaskScriptModel()
        model.script("t1", [send("rewrite"), say("不该到")])
        model.script("c1", [say("不该到")], holding: [1])
        let rig = try await DispatchRig.make(model)
        rig.rig.pool.afterDispatch = { _ in rig.rig.pool.stopFromCard(taskID: "t1") }
        await rig.dispatch("t1")
        try await rig.done("t1")
        try await rig.done("c1")
        #expect(rig.column("t1") == .stopped && rig.column("c1") == .stopped)
    }

    @Test("停一件已经结束的派活方:回「没送到」,还在跑的下级照停")
    func stopEndedParent() async throws {
        let model = TaskScriptModel()
        model.script("t1", [send("rewrite"), nil])
        model.script("c1", [say("不该到")], holding: [1])
        let rig = try await DispatchRig.make(model)
        await rig.dispatch("t1")
        try await rig.done("t1")
        await rig.rig.hub.receive(SourceEvent(id: "s", type: "task.desktop.stop", subject: "t1"), from: "main")
        try await rig.done("c1")
        try await rig.until { !rig.events("task.undelivered").isEmpty }
        #expect(rig.column("t1") == .failed && rig.column("c1") == .stopped && rig.rig.board.rejections.isEmpty)
    }

    @Test("干活 Agent 只停得了自己派出的及其下级")
    func stopOnlyOwn() async throws {
        let model = TaskScriptModel()
        model.script("t9", [say("好")], holding: [1])
        model.script("t1", [send("rewrite"), DispatchRig.call("stop_task", ["task_id": "t9"]),
                            DispatchRig.call("stop_task", ["task_id": "c1"]), say("停掉了"), say("知道了")])
        model.script("c1", [say("不该到")], holding: [1])
        let rig = try await DispatchRig.make(model)
        await rig.dispatch("t9", kind: "rewrite")
        await rig.dispatch("t1")
        try await rig.done("c1")
        try await rig.done("t1")
        #expect(rig.column("c1") == .stopped && rig.column("t9") == .running)
        let refused = model.requests("t1").count >= 3 ? model.heardResults("t1") : []
        #expect(refused.contains { !$0.ok && $0.detail.contains("只能停") })
        model.release("t9", 1)
        try await rig.done("t9")
    }

    @Test("重启:等结果的与在跑的下级各补失败,没有自己接着跑的")
    func restart() async throws {
        let database = TestTempRoot.url.appendingPathComponent("agent-dispatch-\(UUID().uuidString).sqlite")
        let first = TaskScriptModel()
        first.script("t1", [send("rewrite"), say("等它")])
        first.script("c1", [say("不该到")], holding: [1])
        let before = try await DispatchRig.make(first, store: try EventStore(url: database))
        await before.dispatch("t1")
        // 等它真挂起了再「重启」:不然旧实例晚到的进度会写进同一个库
        try await before.until { before.rig.pool.suspended["t1"] != nil && first.requests("c1").count == 1 }
        await before.rig.pool.drainEmits()

        let store = try EventStore(url: database)
        let second = TaskScriptModel()
        let after = try await DispatchRig.make(second, store: store, boundary: store.startupBoundary)
        try await after.done("t1")
        try await after.done("c1")
        #expect(after.column("t1") == .failed && after.column("c1") == .failed)
        #expect(second.requests("t1").isEmpty && second.requests("c1").isEmpty)
        #expect(after.rig.board.rejections.isEmpty, "\(after.rig.board.rejections)")
        before.rig.pool.stopFromCard(taskID: "t1")
    }

    @Test("重启后叫起来的下级:卡上停上级时照看板认得的名单一起停")
    func stopRevivedAfterRestart() async throws {
        let database = TestTempRoot.url.appendingPathComponent("agent-dispatch-\(UUID().uuidString).sqlite")
        let first = TaskScriptModel()
        first.script("t1", [send("rewrite"), say("等它"), say("收口")])
        first.script("c1", [say("第一版")])
        let root = TestTempRoot.url.appendingPathComponent("agent-dispatch-\(UUID().uuidString)")
        let before = try await DispatchRig.make(first, store: try EventStore(url: database), sessions: try DispatchRig.freshSessions(root))
        await before.dispatch("t1")
        try await before.done("t1")
        await before.rig.pool.drainEmits()

        let store = try EventStore(url: database)
        let second = TaskScriptModel()
        second.script("t1", [DispatchRig.call("dispatch_task", ["task_id": "c1", "notice": "再改改"]), say("不该到")], holding: [2])
        second.script("c1", [say("不该到")], holding: [1])
        let after = try await DispatchRig.make(second, store: store, boundary: store.startupBoundary,
                                               sessions: try DispatchRig.freshSessions(root))
        await after.rig.hub.receive(SourceEvent(id: "m", type: "task.desktop.notice", subject: "t1",
                                                body: .object(["text": .string("接着做")])), from: "main")
        try await after.until { second.requests("t1").count == 2 && second.requests("c1").count == 1 }
        let board = after.rig.board
        let spawned = TaskLineage(Dictionary(uniqueKeysWithValues: board.allCards.map { ($0.taskID, TaskFeedBridge.entry($0)) }))
            .unfinishedDescendants(of: "t1").map(\.taskID)
        #expect(spawned == ["c1"])
        after.rig.pool.stopFromCard(taskID: "t1", spawned: spawned)
        try await after.until { after.column("t1") == .stopped && after.column("c1") == .stopped }
        #expect(board.rejections.isEmpty, "\(board.rejections)")
    }
}

extension TaskScriptModel {
    func heardResults(_ task: String) -> [ToolResult] { results(task) }
}
