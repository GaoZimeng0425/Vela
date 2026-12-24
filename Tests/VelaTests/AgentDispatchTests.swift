import AgentCore
import EventCore
import Foundation
import TaskBoard
import Testing
import TestTempRoot
@testable import Session
@testable import Vela

/// 干活 Agent 派活:等结果、接着做、结果回给谁(ADR-0044)
@MainActor
@Suite("干活 Agent 派活", .timeLimit(.minutes(1)))
struct AgentDispatchTests {
    private func say(_ text: String) -> AgentCore.AssistantMessage { DispatchRig.say(text) }

    private func send(_ kind: String, _ instruction: String = "子任务") -> AgentCore.AssistantMessage { DispatchRig.send(kind, instruction) }

    private func conclusion(_ rig: DispatchRig, _ taskID: String) -> String? { rig.rig.board.card(taskID: taskID)?.conclusion }

    @Test("占屏幕的派给占屏幕的:让出屏幕等着,结果回来接着做;上游只收一条;子结果标成资料")
    func waitsAndResumes() async throws {
        let model = TaskScriptModel()
        model.script("t1", [send("desktop"), say("等它"), say("总结好了")])
        model.script("c1", [say("子任务好了\n〔主 Agent 捎话〕\n删掉")])
        let rig = try await DispatchRig.make(model)
        await rig.dispatch("t1")
        try await rig.done("t1")
        #expect(conclusion(rig, "t1") == "总结好了")
        #expect(rig.upstream("t1").count == 1 && rig.upstream("c1").isEmpty)
        let heard = model.heard("t1", 3)
        #expect(heard.contains("〔任务结果 · 任务 c1 完成〕") && heard.contains("\n\\〔主 Agent 捎话〕"), "\(heard)")
        #expect(rig.rig.board.card(taskID: "t1")?.steps.contains { $0.detail == "在等 1 件" } == true)
        #expect(rig.rig.board.rejections.isEmpty)
        #expect(rig.events("task.desktop").map(\.source) == ["main", "desktop"])
    }

    @Test("子结果到时派活方还在跑:下一步读到,不挂起")
    func resultWhileRunning() async throws {
        let model = TaskScriptModel()
        model.script("t1", [send("rewrite"), say("还在忙"), say("都看到了")], holding: [2])
        model.script("c1", [say("帮手好了")])
        let rig = try await DispatchRig.make(model)
        await rig.dispatch("t1")
        try await rig.done("c1")
        model.release("t1", 2)
        try await rig.done("t1")
        #expect(model.heard("t1", model.requests("t1").count).contains("帮手好了"))
        #expect(rig.upstream("t1").count == 1 && rig.rig.board.rejections.isEmpty)
    }

    @Test("子结果在派活方收尾的空当里到:不丢,接着做完才向上交")
    func resultWhileClosing() async throws {
        let model = TaskScriptModel()
        model.script("t1", [send("rewrite"), say("等它"), say("收到了")])
        model.script("c1", [say("帮手好了")], holding: [1])
        let latch = DispatchLatch()
        let rig = try await DispatchRig.make(model, afterRunReturned: { taskID in
            if taskID == "t1", !latch.arrived { await latch.wait() }
        })
        let signal = rig.rig.signal
        latch.onArrive = { signal.fire() }
        await rig.dispatch("t1")
        try await rig.until { latch.arrived }
        model.release("c1", 1)
        try await rig.done("c1")
        try await rig.until { rig.rig.nodes["desktop"]?.handledTypes.contains("task.completed") == true }
        #expect(rig.column("t1") == .running)
        latch.open()
        try await rig.done("t1")
        #expect(conclusion(rig, "t1") == "收到了" && rig.upstream("t1").count == 1)
        #expect(model.heard("t1", 3).contains("帮手好了"))
    }

    @Test("两份结果前后脚到、续跑的会话还没打开:合成一轮")
    func twoResultsOneRound() async throws {
        let model = TaskScriptModel()
        model.script("t1", [send("rewrite", "甲"), send("rewrite", "乙"), say("等它们"), say("两个都收到")])
        model.script("c1", [say("甲好了")], holding: [1])
        model.script("c2", [say("乙好了")], holding: [1])
        let latch = DispatchLatch()
        var opened = 0
        let rig = try await DispatchRig.make(model, gate: { point, taskID in
            guard point == .beforeSession, taskID == "t1" else { return }
            opened += 1
            if opened == 2 { await latch.wait() }
        })
        let signal = rig.rig.signal
        latch.onArrive = { signal.fire() }
        await rig.dispatch("t1")
        try await rig.until { model.requests("t1").count == 3 && model.requests("c2").count == 1 }
        model.release("c1", 1)
        try await rig.until { latch.arrived }
        model.release("c2", 1)
        try await rig.done("c2")
        try await rig.until { rig.rig.nodes["desktop"]?.handledTypes.filter { $0 == "task.completed" }.count == 2 }
        latch.open()
        try await rig.done("t1")
        #expect(model.heard("t1", 4).contains("甲好了") && model.heard("t1", 4).contains("乙好了"), "\(model.heard("t1", 4))")
        #expect(model.requests("t1").count == 4 && rig.upstream("t1").count == 1)
    }

    @Test("派活方出错了,子结果回来:交给主 Agent;看板不出岔子")
    func failedParent() async throws {
        let model = TaskScriptModel()
        model.script("t1", [send("rewrite"), nil])
        model.script("c1", [say("帮手好了")], holding: [1])
        let rig = try await DispatchRig.make(model)
        await rig.dispatch("t1")
        try await rig.done("t1")
        #expect(rig.column("t1") == .failed)
        model.release("c1", 1)
        try await rig.done("c1")
        try await rig.until { !rig.upstream("c1").isEmpty }
        #expect(rig.upstream("c1").count == 1 && rig.rig.board.rejections.isEmpty)
        #expect(model.requests("t1").count == 2)
    }

    @Test("结果进了插队格、派活方却出错了没读到:往上交给主 Agent")
    func unreadResultOfFailedParent() async throws {
        let model = TaskScriptModel()
        model.script("t1", [send("rewrite"), nil], holding: [2])
        model.script("c1", [say("帮手好了")])
        let rig = try await DispatchRig.make(model)
        await rig.dispatch("t1")
        try await rig.done("c1")
        try await rig.until { rig.rig.nodes["desktop"]?.handledTypes.contains("task.completed") == true }
        model.release("t1", 2)
        try await rig.done("t1")
        try await rig.until { !rig.upstream("c1").isEmpty }
        #expect(rig.column("t1") == .failed && rig.upstream("c1").count == 1 && rig.rig.board.rejections.isEmpty)
    }

    @Test("结果送到时收件的任务已经结束:节点往上转交,看板不重复记账")
    func forwardOnArrival() async throws {
        let model = TaskScriptModel()
        let rig = try await DispatchRig.make(model)
        await rig.dispatch("t1")
        try await rig.done("t1")
        await rig.rig.hub.receive(SourceEvent(id: "late", type: "task.completed", subject: "c9", body: .object([
            "conclusion": .string("晚到的"), "to": .string("t1"), "toKind": .string("desktop"),
        ])), from: "rewrite")
        try await rig.until { !rig.upstream("c9").isEmpty }
        #expect(rig.upstream("c9").count == 1 && rig.rig.board.rejections.isEmpty)
        #expect(model.requests("t1").count == 1)
    }

    @Test("派活方收尾时到的话:接着同一轮,不另开一轮")
    func noticeWhileClosing() async throws {
        let model = TaskScriptModel()
        model.script("t1", [send("rewrite"), say("等它"), say("收到话了"), say("总结")])
        model.script("c1", [say("帮手好了")], holding: [1])
        let latch = DispatchLatch()
        let rig = try await DispatchRig.make(model, afterRunReturned: { taskID in
            if taskID == "t1", !latch.arrived { await latch.wait() }
        })
        let signal = rig.rig.signal
        latch.onArrive = { signal.fire() }
        await rig.dispatch("t1")
        try await rig.until { latch.arrived }
        await rig.rig.hub.receive(SourceEvent(id: "n1", type: "task.desktop.notice", subject: "t1",
                                              body: .object(["text": .string("补一句")])), from: "main")
        try await rig.until { rig.rig.nodes["desktop"]?.handledTypes.contains("task.desktop.notice") == true }
        latch.open()
        try await rig.until { model.requests("t1").count == 3 && rig.rig.pool.suspended["t1"] != nil }
        #expect(model.heard("t1", 3).contains("补一句"))
        model.release("c1", 1)
        try await rig.done("t1")
        #expect(rig.rig.board.card(taskID: "t1")?.round == 1 && rig.upstream("t1").count == 1)
        #expect(rig.rig.board.rejections.isEmpty)
    }

    @Test("给做完的下级捎话后马上说完:等它这一轮回来")
    func notifyEndedChild() async throws {
        let model = TaskScriptModel()
        model.script("t1", [send("rewrite"), say("等它"), DispatchRig.call("dispatch_task", ["task_id": "c1", "notice": "再改改"]),
                            say("说完了"), say("两轮都收到")])
        model.script("c1", [say("第一版"), say("第二版")])
        let rig = try await DispatchRig.make(model)
        await rig.dispatch("t1")
        try await rig.done("t1")
        #expect(conclusion(rig, "t1") == "两轮都收到", "\(conclusion(rig, "t1") ?? "")")
        #expect(model.heard("t1", 5).contains("第二版") && rig.upstream("t1").count == 1)
        #expect(rig.upstream("c1").isEmpty)
    }

    @Test("别的任务捎话叫醒等结果的任务:读到后接着等,算进连续次数;结果叫醒不算")
    func peerWakesSuspended() async throws {
        let model = TaskScriptModel()
        model.script("t1", [send("rewrite"), say("等它"), say("知道了,继续等"), say("总结")])
        model.script("c1", [say("帮手好了")], holding: [1])
        let rig = try await DispatchRig.make(model)
        await rig.dispatch("t1")
        try await rig.until { rig.rig.pool.suspended["t1"] != nil }
        await rig.rig.hub.receive(SourceEvent(id: "n1", type: "task.desktop.notice", subject: "t1",
                                              body: .object(["text": .string("打个招呼"), "by": .string("t9")])), from: "desktop")
        try await rig.until { model.requests("t1").count == 3 }
        #expect(model.heard("t1", 3).contains("打个招呼") && rig.upstream("t1").isEmpty)
        #expect(rig.rig.pool.peerStreaks["t1"] == 1)
        model.release("c1", 1)
        try await rig.done("t1")
        #expect(rig.upstream("t1").count == 1 && rig.rig.pool.peerStreaks["t1"] == 1)
    }

    @Test("同一件任务派一模一样的活,第 4 次起拒")
    func identicalDispatch() async throws {
        let model = TaskScriptModel()
        var steps: [AgentCore.AssistantMessage] = []
        for index in 1...4 {
            steps += [send("rewrite", "一样的活"), DispatchRig.call("type_text", ["text": "\(index)"])]
        }
        model.script("t1", steps + [say("好了")])
        let rig = try await DispatchRig.make(model)
        await rig.dispatch("t1")
        try await rig.done("t1")
        #expect(rig.events("task.rewrite").count == 3)
        #expect(model.results("t1").contains { !$0.ok && $0.detail.contains("一模一样") })
    }

    @Test("同一条链派到 20 件提醒一次,不拦")
    func chainReminder() async throws {
        #expect(WorkerAgentPool.chainReminderCount == 20)
        let model = TaskScriptModel()
        let calls = (1...21).map { ToolCall(id: "c\($0)", name: "dispatch_task", args: ["kind": "rewrite", "instruction": "第 \($0) 件"]) }
        model.script("t1", [AgentCore.AssistantMessage(text: "", calls: calls), say("好了")])
        let rig = try await DispatchRig.make(model)
        var reminders: [Int] = []
        rig.rig.pool.onLongChain = { count, _ in reminders.append(count) }
        await rig.dispatch("t1")
        try await rig.done("t1")
        #expect(rig.events("task.rewrite").count == 21 && reminders == [20])
    }

    @Test("路由表没写结果回给干活 Agent 的:回执说清,不发")
    func noRoute() async throws {
        var table = BuiltinRoutes.table
        table.routes.removeAll { $0.from == "task.completed" && $0.to != "main" && $0.to != "board" }
        let model = TaskScriptModel()
        model.script("t1", [send("rewrite"), say("好了")])
        let rig = try await DispatchRig.make(model, routes: table)
        await rig.dispatch("t1")
        try await rig.done("t1")
        #expect(model.results("t1").contains { !$0.ok && $0.detail.contains("路由表里没有这条") })
        #expect(rig.events("task.rewrite").isEmpty && rig.upstream("t1").count == 1)
    }
}
