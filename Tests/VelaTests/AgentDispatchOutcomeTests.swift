import AgentCore
import EventCore
import Foundation
import SecretVault
import TaskBoard
import Testing
import TestTempRoot
@testable import Session
@testable import Vela

/// 子任务的每一种结局都让在等的减一,派活方不会永远停在「等结果」(ADR-0044)
@MainActor
@Suite("干活 Agent 派活:子任务的结局", .timeLimit(.minutes(1)))
struct AgentDispatchOutcomeTests {
    enum Stopper: CaseIterable { case card, main, parent }

    private func say(_ text: String) -> AgentCore.AssistantMessage { DispatchRig.say(text) }

    private func send(_ instruction: String = "子任务") -> AgentCore.AssistantMessage { DispatchRig.send("rewrite", instruction) }

    private func heardAll(_ model: TaskScriptModel, _ task: String) -> String { model.heard(task, model.requests(task).count) }

    private func result(_ rig: DispatchRig, _ id: String, to recipient: String, subject: String = "c9") async {
        await rig.rig.hub.receive(SourceEvent(id: id, type: "task.completed", subject: subject, body: .object([
            "conclusion": .string("晚到的"), "to": .string(recipient), "toKind": .string("desktop"),
        ])), from: "rewrite")
    }

    @Test("下级失败:派活方被叫醒读到原因,接着做完")
    func childFails() async throws {
        let model = TaskScriptModel()
        model.script("t1", [send(), say("等它"), say("知道它失败了")])
        model.script("c1", [nil], holding: [1])
        let rig = try await DispatchRig.make(model)
        await rig.dispatch("t1")
        try await rig.until { rig.rig.pool.suspended["t1"] != nil }
        model.release("c1", 1)
        try await rig.done("t1")
        #expect(heardAll(model, "t1").contains("任务 c1 失败") && rig.upstream("t1").count == 1)
    }

    @Test("单独停掉一件下级(卡上、主 Agent、派活方自己):派活方读到它被停了,还等着另一件", arguments: Stopper.allCases)
    func childStopped(by stopper: Stopper) async throws {
        let model = TaskScriptModel()
        let stop = DispatchRig.call("stop_task", ["task_id": "c1"])
        let opening = stopper == .parent ? [send("甲"), send("乙"), stop] : [send("甲"), send("乙")]
        model.script("t1", opening + [say("等着")])
        model.script("c1", [say("不该到")], holding: [1])
        model.script("c2", [say("乙好了")], holding: [1])
        let rig = try await DispatchRig.make(model)
        await rig.dispatch("t1")
        try await rig.until { model.requests("c2").count == 1 && !model.requests("c1").isEmpty || stopper == .parent }
        switch stopper {
        case .card: rig.rig.pool.stopFromCard(taskID: "c1")
        case .main: await rig.rig.hub.receive(SourceEvent(id: "s", type: "task.rewrite.stop", subject: "c1"), from: "main")
        case .parent: break
        }
        try await rig.done("c1")
        try await rig.until { heardAll(model, "t1").contains("任务 c1") && rig.rig.pool.suspended["t1"] != nil }
        #expect(rig.rig.pool.outstanding("t1") == 1 && rig.column("t1") == .running)
        #expect(heardAll(model, "t1").contains(stopper == .card ? "点了停止" : "这件被停掉了"), "\(heardAll(model, "t1"))")
        model.release("c2", 1)
        try await rig.done("t1")
        #expect(rig.column("t1") == .completed && rig.upstream("t1").count == 1)
    }

    @Test("捎给做完的下级没送到:派活方读到「没送到」,不会一直等")
    func undelivered() async throws {
        let model = TaskScriptModel()
        model.script("t1", [send(), say("等它"), DispatchRig.call("dispatch_task", ["task_id": "c1", "notice": "再改改"]),
                            say("等回话"), say("知道没送到")])
        model.script("c1", [say("第一版")])
        let latch = DispatchLatch()
        let rig = try await DispatchRig.make(model, gate: { point, _ in
            if point == .beforeResumeCheck { await latch.wait() }
        })
        let signal = rig.rig.signal
        latch.onArrive = { signal.fire() }
        await rig.dispatch("t1")
        try await rig.until { latch.arrived && rig.rig.pool.suspended["t1"] != nil }
        rig.rig.pool.stopFromCard(taskID: "c1")
        latch.open()
        try await rig.done("t1")
        #expect(heardAll(model, "t1").contains("没送到"), "\(heardAll(model, "t1"))")
        #expect(rig.upstream("t1").count == 1)
    }

    @Test("兜底:在等的下级接着做没接上、又没有事件发给派活方,照样接着开一轮")
    func strandedWithoutEvent() async throws {
        let model = TaskScriptModel()
        model.script("t1", [send("甲"), send("乙"), say("等它们"), say("甲到了,等乙"), say("乙到了,等甲重做"), say("总结")])
        model.script("c1", [say("甲好了")], holding: [1])
        model.script("c2", [say("乙好了")], holding: [1])
        let latch = DispatchLatch()
        let rig = try await DispatchRig.make(model, gate: { point, _ in
            if point == .beforeResumeCheck { await latch.wait() }
        })
        let signal = rig.rig.signal
        latch.onArrive = { signal.fire() }
        await rig.dispatch("t1")
        try await rig.until { model.requests("t1").count == 3 && rig.rig.pool.suspended["t1"] != nil }
        model.release("c1", 1)
        try await rig.until { model.requests("t1").count == 4 && rig.rig.pool.suspended["t1"] != nil }
        await rig.rig.hub.receive(SourceEvent(id: "n", type: "task.rewrite.notice", subject: "c1",
                                              body: .object(["text": .string("重做")])), from: "main")
        try await rig.until { latch.arrived }
        model.release("c2", 1)
        try await rig.until { model.requests("t1").count == 5 && rig.rig.pool.suspended["t1"] != nil }
        rig.rig.pool.stopFromCard(taskID: "c1")
        latch.open()
        try await rig.done("t1")
        #expect(model.requests("t1").count == 6 && heardAll(model, "t1").contains("派出去的任务都结束了"))
        #expect(rig.upstream("t1").count == 1)
    }

    @Test("派活事件被 hub 拒收:回执说没发出,派活方不等它")
    func dispatchRejected() async throws {
        let model = TaskScriptModel()
        model.script("t1", [send(), say("好了")])
        let rig = try await DispatchRig.make(model)
        // 同号的事件先占住:派活那条按重复拒收
        await rig.rig.hub.receive(SourceEvent(id: "c1:dispatch", type: "task.progress", subject: "zz",
                                              body: .object(["phase": .string("start")])), from: "desktop")
        await rig.dispatch("t1")
        try await rig.done("t1")
        #expect(model.results("t1").contains { !$0.ok && $0.detail.contains("没有发出去") })
        #expect(rig.rig.pool.suspended.isEmpty && rig.upstream("t1").count == 1)
    }

    @Test("下级的结果事件没记下:不靠事件,直接交给派活方")
    func resultEventLost() async throws {
        let model = TaskScriptModel()
        model.script("t1", [send(), say("等它"), say("收到了")])
        model.script("c1", [say("帮手好了")], holding: [1])
        let rig = try await DispatchRig.make(model)
        await rig.dispatch("t1")
        try await rig.until { rig.rig.pool.suspended["t1"] != nil }
        await rig.rig.hub.receive(SourceEvent(id: "c1:completed", type: "task.progress", subject: "zz",
                                              body: .object(["phase": .string("start")])), from: "rewrite")
        model.release("c1", 1)
        try await rig.done("t1")
        #expect(heardAll(model, "t1").contains("帮手好了"))
    }

    @Test("派活方被停:还没读到的子结果往上走,不再叫它")
    func stoppedParentNotWoken() async throws {
        let model = TaskScriptModel()
        model.script("t1", [send(), say("不该读到")], holding: [2])
        model.script("c1", [say("帮手好了")])
        let rig = try await DispatchRig.make(model)
        await rig.dispatch("t1")
        try await rig.done("c1")
        try await rig.until { rig.rig.nodes["desktop"]?.handledTypes.contains("task.completed") == true }
        rig.rig.pool.stopFromCard(taskID: "t1")
        try await rig.done("t1")
        try await rig.until { !rig.upstream("c1").isEmpty }
        #expect(rig.column("t1") == .stopped && model.requests("t1").count == 2 && rig.upstream("c1").count == 1)
    }

    @Test("整棵一起停的:发给中间那件的晚到结果不往上走")
    func cascadedDoesNotBubble() async throws {
        let model = TaskScriptModel()
        model.script("t1", [send(), say("等它")])
        model.script("c1", [say("不该到")], holding: [1])
        let rig = try await DispatchRig.make(model)
        await rig.dispatch("t1")
        try await rig.until { rig.rig.pool.suspended["t1"] != nil && model.requests("c1").count == 1 }
        rig.rig.pool.stopFromCard(taskID: "t1")
        try await rig.done("t1")
        try await rig.done("c1")
        await result(rig, "late", to: "c1")
        try await rig.until { rig.rig.nodes["desktop"]?.handledTypes.contains("task.completed") == true }
        await rig.rig.pool.drainEmits()
        #expect(rig.upstream("c9").isEmpty)
    }

    @Test("任务号被当成密钥:收件人照样读得出,结果回到派活方")
    func maskedRecipient() async throws {
        let masker = SecretMasker(vault: InMemoryVault())
        let parent = "ev-16-desktop"
        let model = TaskScriptModel()
        model.script(parent, [DispatchRig.call("type_text", ["text": "password: \(parent)"])])
        // 记成密钥以后,发给模型的开场里任务号是占位符,脚本按占位符另排
        model.script("⟦secret:1⟧", [send(), say("等它"), say("收到了")])
        model.script("c1", [say("帮手好了")], holding: [1])
        let store = EventStore.inMemory(textRedactor: { masker.redactForDisk($0) }, programFields: TaskRouteRules.programFields)
        let rig = try await DispatchRig.make(model, store: store, masker: masker)
        await rig.dispatch(parent)
        try await rig.until { rig.rig.pool.suspended[parent] != nil }
        #expect(masker.redactForDisk("编号 \(parent)") != "编号 \(parent)", "前提:任务号已经被记成密钥")
        model.release("c1", 1)
        try await rig.done(parent)
        #expect(rig.events("task.completed").first { $0.subject == "c1" }.flatMap { ResultAddress($0.body) }?.taskID == parent)
    }

    @Test("收件人读不出:当没写,归主 Agent", arguments: ["⟦secret:1⟧", "", "a b"])
    func unreadableRecipient(to: String) {
        #expect(ResultAddress(.object(["to": .string(to), "toKind": .string("desktop")])) == nil)
        #expect(ResultAddress(.object(["to": .string("t1"), "toKind": .string(to)])) == nil)
        #expect(ResultAddress(.object(["to": .string("t1"), "toKind": .string("desktop")]))?.taskID == "t1")
    }
}
