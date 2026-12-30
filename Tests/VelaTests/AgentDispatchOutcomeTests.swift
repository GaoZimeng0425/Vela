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
@Suite("干活 Agent 派活:子任务的结局", .timeLimit(.minutes(5)))
struct AgentDispatchOutcomeTests {
    enum Stopper: CaseIterable { case card, main }

    private func say(_ text: String) -> AgentCore.AssistantMessage { DispatchRig.say(text) }

    private func send(_ instruction: String = "子任务") -> AgentCore.AssistantMessage { DispatchRig.send("rewrite", instruction) }

    private func heardAll(_ model: TaskScriptModel, _ task: String) -> String { model.heard(task, model.requests(task).count) }

    private func result(_ rig: DispatchRig, _ id: String, to recipient: String, subject: String = "c9") async {
        await rig.rig.hub.receive(SourceEvent(id: id, type: "task.completed", subject: subject, body: .object([
            "conclusion": .string("晚到的"), "to": .string(recipient), "toKind": .string("desktop"),
        ])), from: "rewrite")
    }

    enum Ending: CaseIterable { case failed, card, main, parent, queued, beforeArrival, waiting }

    private func script(_ ending: Ending) -> TaskScriptModel {
        let model = TaskScriptModel()
        let stop = DispatchRig.call("stop_task", ["task_id": "c1"])
        let opening = DispatchRig.send(ending == .queued ? "desktop" : "rewrite", "子任务")
        model.script("t9", [say("好")], holding: [1])
        model.script("t1", ending == .parent ? [opening, stop, say("停了")] : [opening, say("等它"), say("总结")])
        model.script("c1", ending == .waiting ? [send("孙任务"), say("等它")] : [ending == .failed ? nil : say("不该到")],
                     holding: ending == .waiting ? [] : [1])
        model.script("c2", [say("不该到")], holding: [1])
        return model
    }

    @Test("下级不管怎么收场,派活方都接着往下走", arguments: Ending.allCases)
    func everyEnding(_ ending: Ending) async throws {
        let model = script(ending)
        let rig = try await DispatchRig.make(model)
        let pool = rig.rig.pool
        if ending == .beforeArrival { pool.afterDispatch = { pool.stopFromCard(taskID: $0) } }
        if ending == .queued { await rig.dispatch("t9") }
        await rig.dispatch("t1", kind: "rewrite")
        if ending != .parent, ending != .beforeArrival {
            try await rig.until { pool.suspended["t1"] != nil && (ending != .waiting || pool.suspended["c1"] != nil) }
        }
        switch ending {
        case .failed: model.release("c1", 1)
        case .card, .queued, .waiting: pool.stopFromCard(taskID: "c1")
        case .main: await rig.rig.hub.receive(SourceEvent(id: "s", type: "task.rewrite.stop", subject: "c1"), from: "main")
        case .parent, .beforeArrival: break
        }
        try await rig.done("t1")
        try await rig.done("c1")
        let heard = heardAll(model, "t1")
        let expected = switch ending {
        case .failed: "任务 c1 失败"
        case .main: "这件被停掉了"
        case .parent: ""
        default: "点了停止"
        }
        if ending == .parent {
            #expect(!heard.contains("任务结果"), "\(heard)")
        } else {
            #expect(heard.contains(expected), "\(heard)")
        }
        #expect(rig.column("t1") == .completed && rig.upstream("t1").count == 1 && pool.suspended.isEmpty)
        #expect(rig.rig.board.rejections.isEmpty, "\(rig.rig.board.rejections)")
        model.release("t9", 1)
    }

    @Test("单独停掉一件下级(卡上、主 Agent):派活方读到它被停了,还等着另一件", arguments: Stopper.allCases)
    func childStopped(by stopper: Stopper) async throws {
        let model = TaskScriptModel()
        model.script("t1", [send("甲"), send("乙"), say("等着")])
        model.script("c1", [say("不该到")], holding: [1])
        model.script("c2", [say("乙好了")], holding: [1])
        let rig = try await DispatchRig.make(model)
        await rig.dispatch("t1")
        try await rig.until { model.requests("c2").count == 1 && !model.requests("c1").isEmpty }
        switch stopper {
        case .card: rig.rig.pool.stopFromCard(taskID: "c1")
        case .main: await rig.rig.hub.receive(SourceEvent(id: "s", type: "task.rewrite.stop", subject: "c1"), from: "main")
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

    enum Masked: CaseIterable { case parent, child, kind }

    private static func redactor(_ masked: Masked, secret: String, masker: SecretMasker) -> @Sendable (String) -> String {
        if masked == .kind { return { $0.replacingOccurrences(of: secret, with: "⟦secret:9⟧") } }
        return { masker.redactForDisk($0) }
    }

    @Test("编号被记成密钥(落库走真的脱敏):by / to / toKind 照样读得出,结果回到派活方", arguments: Masked.allCases)
    func maskedRecipient(_ masked: Masked) async throws {
        let masker = SecretMasker(vault: InMemoryVault())
        let parent = masked == .parent ? "ev-16-desktop" : "t1"
        let child = masked == .child ? "ev-17-rewrite" : "c1"
        let secret = switch masked {
        case .parent: parent
        case .child: child
        case .kind: "desktop"
        }
        let model = TaskScriptModel()
        let type = DispatchRig.call("type_text", ["text": "password: \(secret)"])
        // 记成密钥以后,发给模型的开场里那个编号是占位符,脚本按占位符另排
        if masked == .parent {
            model.script(parent, [type])
            model.script("⟦secret:1⟧", [send(), say("等它"), say("收到了")])
        } else {
            model.script(parent, [type, send(), say("等它"), say("收到了")])
        }
        let childKey = masked == .child ? "⟦secret:1⟧" : child
        model.script(childKey, [say("帮手好了")], holding: [1])
        // 种类名这么短、没数字,对换处不会自己记成密钥:这一例让脱敏直接把它抹掉,接线(programFields)还是真的
        let redact = Self.redactor(masked, secret: secret, masker: masker)
        let store = EventStore.inMemory(textRedactor: redact, programFields: TaskRouteRules.programFields)
        let rig = try await DispatchRig.make(model, store: store, masker: masker)
        rig.rig.pool.makeTaskID = { child }
        await rig.dispatch(parent)
        try await rig.until { rig.rig.pool.suspended[parent] != nil }
        #expect(redact("编号 \(secret)") != "编号 \(secret)", "前提:它已经被记成密钥")
        model.release(childKey, 1)
        try await rig.done(parent)
        let dispatched = rig.events("task.rewrite").first
        #expect(MainAgentPort.fields(dispatched?.body ?? .null)["by"] == parent)
        let returned = rig.events("task.completed").first { $0.subject == child }.flatMap { ResultAddress($0.body) }
        #expect(returned?.taskID == parent && returned?.kind == "desktop")
        #expect(rig.upstream(parent).count == 1 && rig.upstream(child).isEmpty)
    }

    @Test("派出以后路由表重载、结果回不到派活方:往上交给主 Agent,派活方读到送不回来、接着做")
    func routeRemovedWhileWaiting() async throws {
        let model = TaskScriptModel()
        model.script("t1", [send(), say("等它"), say("知道了")])
        model.script("c1", [say("帮手好了")], holding: [1])
        let rig = try await DispatchRig.make(model)
        await rig.dispatch("t1")
        try await rig.until { rig.rig.pool.suspended["t1"] != nil }
        // 挂起着的那种 agent 还算有活:重载配置时不会被摘掉
        #expect(rig.rig.pool.hasWork(kind: "desktop"))
        var table = BuiltinRoutes.table
        table.routes.removeAll { $0.from == "task.completed" && $0.to == "desktop" }
        await rig.rig.hub.install(table)
        model.release("c1", 1)
        try await rig.done("t1")
        try await rig.until { !rig.upstream("c1").isEmpty }
        #expect(heardAll(model, "t1").contains("任务 c1 的结果送不回来"), "\(heardAll(model, "t1"))")
        #expect(rig.upstream("c1").count == 1 && rig.upstream("t1").count == 1 && rig.rig.pool.suspended.isEmpty)
        #expect(rig.rig.board.rejections.isEmpty, "\(rig.rig.board.rejections)")
    }

    @Test("收件人读不出:当没写,归主 Agent", arguments: ["⟦secret:1⟧", "", "a b"])
    func unreadableRecipient(to: String) {
        #expect(ResultAddress(.object(["to": .string(to), "toKind": .string("desktop")])) == nil)
        #expect(ResultAddress(.object(["to": .string("t1"), "toKind": .string(to)])) == nil)
        #expect(ResultAddress(.object(["to": .string("t1"), "toKind": .string("desktop")]))?.taskID == "t1")
    }
}
