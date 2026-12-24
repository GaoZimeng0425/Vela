import AgentCore
import EventCore
import Foundation
import TaskBoard
import Testing
import TestTempRoot
@testable import Session
@testable import Vela

/// 评审补的几条(ADR-0044):停止落在中途、记号不过轮、捎话在路上
@MainActor
@Suite("干活 Agent 派活:评审补的", .timeLimit(.minutes(1)))
struct AgentDispatchReviewTests {
    private func say(_ text: String) -> AgentCore.AssistantMessage { DispatchRig.say(text) }

    private func send(_ instruction: String = "子任务") -> AgentCore.AssistantMessage { DispatchRig.send("rewrite", instruction) }

    private func notice(_ target: String, _ text: String) -> AgentCore.AssistantMessage {
        DispatchRig.call("dispatch_task", ["task_id": target, "notice": text])
    }

    private func mainSays(_ rig: DispatchRig, _ taskID: String, kind: String) async {
        await rig.rig.hub.receive(SourceEvent(id: UUID().uuidString, type: "task.\(kind).notice", subject: taskID,
                                              body: .object(["text": .string("接着做")])), from: "main")
    }

    @Test("停止落在派活查路由之后、记下级之前:不派出去")
    func stopBeforeAdopt() async throws {
        let model = TaskScriptModel()
        model.script("t1", [send(), say("不该到")])
        let rig = try await DispatchRig.make(model)
        let pool = rig.rig.pool
        pool.makeTaskID = {
            pool.stopFromCard(taskID: "t1")
            return "c1"
        }
        await rig.dispatch("t1")
        try await rig.done("t1")
        #expect(rig.column("t1") == .stopped && rig.events("task.rewrite").isEmpty)
    }

    @Test("停止落在派活事件交出的当口:下级不开工")
    func stopWhileEmitting() async throws {
        let model = TaskScriptModel()
        model.script("t1", [send(), say("不该到")])
        model.script("c1", [say("不该到")])
        let rig = try await DispatchRig.make(model)
        let pool = rig.rig.pool
        pool.makeTaskID = {
            Task { @MainActor in pool.stopFromCard(taskID: "t1") }
            return "c1"
        }
        await rig.dispatch("t1")
        try await rig.done("t1")
        try await rig.done("c1")
        #expect(rig.column("c1") == .stopped && model.requests("c1").isEmpty)
    }

    /// t1 收到 c1 的结果后捎话给它,那句话停在路上(收话的节点断开着)
    private func noticeInTransit(_ model: TaskScriptModel) async throws -> DispatchRig {
        model.script("t1", [send(), say("等它"), notice("c1", "再改改"), say("说完了"), say("都收到")], holding: [3])
        model.script("c1", [say("第一版"), say("第二版")], holding: [1])
        let rig = try await DispatchRig.make(model)
        await rig.dispatch("t1")
        try await rig.until { rig.rig.pool.suspended["t1"] != nil }
        model.release("c1", 1)
        try await rig.until { model.requests("t1").count == 3 }
        try await rig.done("c1")
        await rig.rig.hub.disconnect("rewrite")
        model.release("t1", 3)
        try await rig.until { rig.rig.pool.suspended["t1"] != nil }
        return rig
    }

    @Test("捎给下级的话还在路上就说完了:等着,话到了下级接着做")
    func noticeStillInTransit() async throws {
        let model = TaskScriptModel()
        let rig = try await noticeInTransit(model)
        #expect(rig.upstream("t1").isEmpty && rig.rig.pool.outstanding("t1") == 1)
        await rig.rig.hub.connect(WorkerAgentNode(id: "rewrite", pool: rig.rig.pool))
        try await rig.done("t1")
        #expect(model.heard("t1", model.requests("t1").count).contains("第二版") && rig.upstream("t1").count == 1)
    }

    @Test("捎给下级的话还在路上时派活方被停:话到了下级也不再开一轮")
    func stopWithNoticeInTransit() async throws {
        let model = TaskScriptModel()
        let rig = try await noticeInTransit(model)
        rig.rig.pool.stopFromCard(taskID: "t1")
        try await rig.done("t1")
        await rig.rig.hub.connect(WorkerAgentNode(id: "rewrite", pool: rig.rig.pool))
        try await rig.until { !rig.events("task.undelivered").isEmpty }
        await rig.rig.pool.drainEmits()
        #expect(model.requests("c1").count == 1 && rig.rig.board.card(taskID: "c1")?.round == 1)
    }

    @Test("上上级停掉孙子:中间那件读到它被停了,不拿「在等」当结论")
    func grandparentStops() async throws {
        let model = TaskScriptModel()
        model.script("t1", [send(), DispatchRig.call("stop_task", ["task_id": "c2"]), say("等它")], holding: [2])
        model.script("c1", [send("孙任务"), say("在等"), say("知道孙子停了")])
        model.script("c2", [say("不该到")], holding: [1])
        let rig = try await DispatchRig.make(model)
        await rig.dispatch("t1")
        try await rig.until { rig.rig.pool.suspended["c1"] != nil && model.requests("t1").count == 2 }
        model.release("t1", 2)
        try await rig.done("t1")
        #expect(model.heard("c1", model.requests("c1").count).contains("这件被停掉了"))
        #expect(rig.rig.board.card(taskID: "c1")?.conclusion == "知道孙子停了")
    }

    @Test("接上旧会话途中被整棵停过的下级,之后再叫起来:结果照样给派活方")
    func marksDoNotOutliveRound() async throws {
        let model = TaskScriptModel()
        model.script("t1", [send(), say("等它"), say("新一轮"), say("收到第二版")], holding: [2, 3])
        model.script("c1", [say("第一版"), say("第二版")])
        let latch = DispatchLatch()
        let rig = try await DispatchRig.make(model, gate: { point, taskID in
            if point == .beforeResumeCheck, taskID == "c1", !latch.arrived { await latch.wait() }
        })
        let signal = rig.rig.signal
        latch.onArrive = { signal.fire() }
        await rig.dispatch("t1")
        try await rig.done("c1")
        try await rig.until { model.requests("t1").count == 2 }
        await mainSays(rig, "c1", kind: "rewrite")
        try await rig.until { latch.arrived }
        rig.rig.pool.stopFromCard(taskID: "t1")
        latch.open()
        try await rig.done("t1")
        await mainSays(rig, "t1", kind: "desktop")
        try await rig.until { model.requests("t1").count == 3 }
        await mainSays(rig, "c1", kind: "rewrite")
        try await rig.until { rig.rig.board.card(taskID: "c1")?.round == 2 && rig.column("c1") == .completed }
        await rig.rig.pool.drainEmits()
        model.release("t1", 3)
        try await rig.until { rig.rig.board.card(taskID: "t1")?.round == 2 && rig.column("t1") == .completed }
        #expect(model.heard("t1", model.requests("t1").count).contains("第二版"))
    }

    @Test("捎给主 Agent 的一模一样的话,第 4 次起拒")
    func identicalNoticeToMain() async throws {
        let model = TaskScriptModel()
        var steps: [AgentCore.AssistantMessage] = []
        for index in 1...4 {
            steps += [notice("main", "一样的话"), DispatchRig.call("type_text", ["text": "\(index)"])]
        }
        model.script("t1", steps + [say("好了")])
        let rig = try await DispatchRig.make(model)
        await rig.dispatch("t1")
        try await rig.done("t1")
        #expect(rig.events("task.main.notice").count == 3)
        #expect(model.results("t1").contains { !$0.ok && $0.detail.contains("一模一样") })
    }

    /// 停根落在第几次发号上、当场停还是让到下一个挂起点停
    @Test("每件再派两件的树,停根之后 200 毫秒没有还活着的", .timeLimit(.minutes(1)), arguments: [1, 30])
    func stopGrowingTree(concurrent: Int) async throws {
        for turn in 1...14 {
            for deferred in [false, true] {
                try await stopTree(concurrent: concurrent, atID: turn, deferred: deferred)
            }
        }
    }

    private func stopTree(concurrent: Int, atID: Int, deferred: Bool) async throws {
        let rig = await WorkerAgentPoolTests().makeRig(
            WorkerAgentPoolTests.Model([]), profiles: [AgentProfile.desktop, DispatchRig.helper(concurrent: concurrent)],
            sessions: try DispatchRig.freshSessions(), wrap: { _ in TreeModel() })
        let pool = rig.pool
        var issued = 0
        pool.makeTaskID = {
            issued += 1
            if issued == atID {
                if deferred { Task { @MainActor in pool.stopFromCard(taskID: "t1") } } else { pool.stopFromCard(taskID: "t1") }
            }
            return "c\(issued)"
        }
        await rig.hub.receive(SourceEvent(id: "d", type: "task.rewrite", subject: "t1",
                                          body: .object(["instruction": .string("L0")])), from: "main")
        try await rig.until { rig.board.card(taskID: "t1")?.column.isFinished == true }
        let label = "并发 \(concurrent)、第 \(atID) 个号、deferred \(deferred)"
        try await quiesce(pool, rig.store, requests: { (try? rig.store.events(in: 0...Int.max).events.count) ?? 0 }, label)
        #expect(pool.running.isEmpty && pool.waiting.isEmpty && pool.suspended.isEmpty && pool.reviving.isEmpty, "\(label)")
        #expect(rig.board.allCards.allSatisfy { $0.column.isFinished }, "\(label)")
    }
}

/// 三层以内的任务,开场各派两件,之后说完
private struct TreeModel: LanguageModel {
    func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, Error> {
        let users = request.items.compactMap { item -> String? in if case .user(let text) = item { text } else { nil } }
        let opening = users.first { $0.hasPrefix("〔任务 ") } ?? ""
        let instruction = opening.split(separator: "\n").dropFirst().first.map(String.init) ?? ""
        let depth = Int(instruction.dropFirst().prefix(1)) ?? 0
        let started = request.items.contains { item in if case .toolResult = item { true } else { false } }
        let calls = depth < 3 && !started ? ["a", "b"].map { side in
            ToolCall(id: side, name: "dispatch_task", args: ["kind": "rewrite", "instruction": "L\(depth + 1)\(side)"])
        } : []
        return AsyncThrowingStream { continuation in
            let running = Task {
                await Task.yield()
                guard !Task.isCancelled else { return continuation.finish(throwing: CancellationError()) }
                continuation.yield(.done(AssistantMessage(text: calls.isEmpty ? "好" : "", calls: calls)))
                continuation.finish()
            }
            continuation.onTermination = { _ in running.cancel() }
        }
    }
}
