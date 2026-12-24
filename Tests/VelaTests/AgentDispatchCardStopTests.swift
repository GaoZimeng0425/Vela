import AgentCore
import EventCore
import Foundation
import TaskBoard
import Testing
import TestTempRoot
@testable import Session
@testable import Vela

/// 三层以内:开场各派两件;派完(或到了底层)给根和别的任务各捎一句,再说完。根派完就出错
private final class ChatterModel: LanguageModel, @unchecked Sendable {
    private let lock = NSLock()
    private var requests = 0
    var onRequest: (@Sendable () -> Void)?

    var count: Int { lock.withLock { requests } }

    private struct Broken: Error {}

    func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, Error> {
        lock.withLock { requests += 1 }
        onRequest?()
        let users = request.items.compactMap { item -> String? in if case .user(let text) = item { text } else { nil } }
        let lines = (users.first { $0.hasPrefix("〔任务 ") } ?? "").split(separator: "\n")
        let instruction = lines.dropFirst().first.map(String.init) ?? ""
        let depth = Int(instruction.dropFirst().prefix(1)) ?? 0
        let results = request.items.filter { item in if case .toolResult = item { true } else { false } }.count
        let seed = instruction.unicodeScalars.reduce(results) { $0 + Int($1.value) }
        var calls: [ToolCall] = []
        if depth < 3, results == 0 {
            calls = ["a", "b"].map { side in
                ToolCall(id: side, name: "dispatch_task", args: ["kind": "rewrite", "instruction": "\(instruction)\(side)"
                        .replacingOccurrences(of: "L\(depth)", with: "L\(depth + 1)")])
            }
        } else if depth > 0, results <= (depth < 3 ? 2 : 0) {
            calls = ["t1", "c\(seed % 14 + 1)"].enumerated().map { index, target in
                ToolCall(id: "n\(index)", name: "dispatch_task", args: ["task_id": target, "notice": "再看看 \(seed)"])
            }
        }
        let fails = depth == 0 && results > 0
        let reply = calls
        return AsyncThrowingStream { continuation in
            let task = Task {
                try? await Task.sleep(for: .milliseconds(1 + seed % 3))
                if fails { return continuation.finish(throwing: Broken()) }
                continuation.yield(.done(AssistantMessage(text: reply.isEmpty ? "好" : "", calls: reply)))
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

/// 卡上点停止时,被点的那件早已结束、重启后家谱只剩看板上那份、同级的话还在路上:停完谁也不再开一轮(ADR-0044)
@MainActor
@Suite("干活 Agent 派活:卡上停整棵", .timeLimit(.minutes(1)))
struct AgentDispatchCardStopTests {
    private func say(_ text: String) -> AgentCore.AssistantMessage { DispatchRig.say(text) }

    private func send(_ instruction: String) -> AgentCore.AssistantMessage { DispatchRig.send("rewrite", instruction) }

    private func notice(_ target: String) -> AgentCore.AssistantMessage {
        DispatchRig.call("dispatch_task", ["task_id": target, "notice": "再改改"])
    }

    private func toolCall(_ target: String) -> ToolCall {
        ToolCall(id: "n", name: "dispatch_task", args: ["task_id": target, "notice": "再改改"])
    }

    /// 等到停干净(没有任务还开着、没有话和结果在路上、投递都取走了、模型没有新请求),最多 5 秒;到上限记一笔停在哪
    private func quiesce(_ pool: WorkerAgentPool, _ store: EventStore, requests: () -> Int, _ label: String = "",
                         sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        var seen = -1
        while true {
            await pool.drainEmits()
            let left = leftover(pool, store)
            if left.isEmpty, seen == requests() { return }
            seen = requests()
            guard ContinuousClock.now < deadline else {
                Issue.record("等了 5 秒还没停干净 \(label):\(left.isEmpty ? "模型还在收请求" : left)", sourceLocation: sourceLocation)
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func leftover(_ pool: WorkerAgentPool, _ store: EventStore) -> String {
        let tree = pool.delegations
        let pending = BuiltinRoutes.workerKinds.flatMap { (try? store.deliveries(for: $0, states: [.pending])) ?? [] }.map(\.seq)
        let parts: [(String, [String])] = [
            ("在跑", Array(pool.running.keys)), ("排队", pool.waiting.map(\.task.taskID)), ("在等", Array(pool.suspended.keys)),
            ("在重开", Array(pool.reviving.keys)), ("派活没送到", Array(tree.unarrived)), ("捎话在路上", Array(tree.noticesInTransit.keys)),
            ("别家的话在路上", Array(tree.peerNoticesInTransit.keys)), ("结果在路上", Array(tree.resultsInTransit.keys)),
            ("投递没取走", pending.map(String.init)),
        ]
        return parts.filter { !$0.1.isEmpty }.map { "\($0.0) \($0.1.sorted())" }.joined(separator: ";")
    }

    private func settle(_ rig: DispatchRig) async throws {
        try await quiesce(rig.rig.pool, rig.rig.store, requests: { rig.model.count })
    }

    @Test("根出错结束、下级还在跑:停根之后,下级的话(已在路上,或停完才发出)叫不起它", arguments: [true, false])
    func endedRoot(_ inTransit: Bool) async throws {
        let model = TaskScriptModel()
        model.script("t1", [send("甲"), send("乙"), nil])
        model.script("c1", [say("第一版")])
        model.script("c2", [notice("t1"), say("不该到")], holding: inTransit ? [1, 2] : [1])
        let rig = try await DispatchRig.make(model)
        let pool = rig.rig.pool
        await rig.dispatch("t1")
        try await rig.done("t1")
        try await rig.done("c1")
        try await rig.until { model.requests("c2").count == 1 }
        await pool.drainEmits()
        if inTransit {
            await rig.rig.hub.disconnect("desktop")
            model.release("c2", 1)
            try await rig.until { model.requests("c2").count == 2 }
            pool.stopFromCard(taskID: "t1")
            await rig.rig.hub.connect(WorkerAgentNode(id: "desktop", pool: pool))
        } else {
            pool.stopFromCard(taskID: "t1")
            _ = await pool.perform(toolCall("t1"), by: "c2")
        }
        try await rig.done("c2")
        try await settle(rig)
        #expect(model.requests("t1").count == 3 && rig.rig.board.card(taskID: "t1")?.round == 1)
    }

    /// 根开场派两件就出错结束,下面的接着互派、互捎话;在根结束后的第几次请求上点按钮
    @Test("树根已结束、下面还在跑,互派互捎话,随时点按钮:停完谁也不再开一轮", arguments: [30, 4, 1])
    func stopChatteringTree(concurrent: Int) async throws {
        for click in [0, 1, 2, 3, 5, 7, 10, 14, 19, 25] { try await stopChattering(concurrent: concurrent, afterRequests: click) }
    }

    private func stopChattering(concurrent: Int, afterRequests: Int) async throws {
        let model = ChatterModel()
        let rig = await WorkerAgentPoolTests().makeRig(
            WorkerAgentPoolTests.Model([]), profiles: [AgentProfile.desktop, DispatchRig.helper(concurrent: concurrent)],
            sessions: try DispatchRig.freshSessions(), wrap: { _ in model })
        let pool = rig.pool
        var issued = 0
        pool.makeTaskID = {
            issued += 1
            return "c\(issued)"
        }
        var clicked: [String: Int]?
        var requestsAtRootEnd: Int?
        let click = { @MainActor in
            guard clicked == nil, rig.board.card(taskID: "t1")?.column.isFinished == true else { return }
            let start = requestsAtRootEnd ?? model.count
            requestsAtRootEnd = start
            guard model.count - start >= afterRequests else { return }
            clicked = self.rounds(pool)
            pool.stopFromCard(taskID: "t1")
        }
        model.onRequest = { Task { @MainActor in click() } }
        await rig.hub.receive(SourceEvent(id: "d", type: "task.rewrite", subject: "t1",
                                          body: .object(["instruction": .string("L0")])), from: "main")
        try await rig.until { rig.board.card(taskID: "t1")?.column.isFinished == true }
        // 整棵已经静下来、还没数到那一次:现在点
        var seen = -1
        let deadline = ContinuousClock.now + .seconds(5)
        while clicked == nil, seen != model.count, ContinuousClock.now < deadline {
            seen = model.count
            try await Task.sleep(for: .milliseconds(50))
        }
        if clicked == nil {
            clicked = rounds(pool)
            pool.stopFromCard(taskID: "t1")
        }
        let label = "并发 \(concurrent)、根结束后第 \(afterRequests) 次请求"
        try await quiesce(pool, rig.store, requests: { model.count }, label)
        #expect(pool.running.isEmpty && pool.waiting.isEmpty && pool.suspended.isEmpty && pool.reviving.isEmpty, "\(label)")
        let before = try #require(clicked)
        let reopened = rounds(pool).filter { $0.value > before[$0.key, default: 1] }
        #expect(reopened.isEmpty, "\(label):停完又开了一轮 \(reopened)")
    }

    /// 每件任务现在(或结束时)是第几轮
    private func rounds(_ pool: WorkerAgentPool) -> [String: Int] {
        var rounds = pool.ended.mapValues(\.round)
        for (id, run) in pool.running { rounds[id] = run.task.round }
        for item in pool.waiting { rounds[item.task.taskID] = item.task.round }
        for (id, held) in pool.suspended { rounds[id] = held.task.round }
        return rounds
    }

    enum AfterRestart: CaseIterable { case noticeFromRootInTransit, childResuming, siblingCallsAfterStop }

    /// 重启前 t1 派 c1、c2 都做完;重启后池子里没有家谱,只有看板上那份
    private func restarted(_ second: TaskScriptModel, gate: (@MainActor (WorkerAgentRunner.GatePoint, String) async -> Void)? = nil)
        async throws -> DispatchRig {
        let database = TestTempRoot.url.appendingPathComponent("card-stop-\(UUID().uuidString).sqlite")
        let root = TestTempRoot.url.appendingPathComponent("card-stop-\(UUID().uuidString)")
        let first = TaskScriptModel()
        first.script("t1", [send("甲"), send("乙"), say("等它"), say("收口")])
        first.script("c1", [say("第一版")])
        first.script("c2", [say("第一版")])
        let before = try await DispatchRig.make(first, store: try EventStore(url: database), sessions: try DispatchRig.freshSessions(root))
        await before.dispatch("t1")
        try await before.done("t1")
        try await before.done("c1")
        try await before.done("c2")
        await before.rig.pool.drainEmits()
        let store = try EventStore(url: database)
        return try await DispatchRig.make(second, store: store, boundary: store.startupBoundary,
                                          sessions: try DispatchRig.freshSessions(root), gate: gate)
    }

    private func mainSays(_ rig: DispatchRig, _ type: String, _ taskID: String) async {
        await rig.rig.hub.receive(SourceEvent(id: "m-\(UUID().uuidString)", type: type, subject: taskID,
                                              body: .object(["text": .string("接着做")])), from: "main")
    }

    @Test("重启后叫起来的根:停它之后,重启前做完的下级不被话叫起来", arguments: AfterRestart.allCases)
    func finishedChildAfterRestart(_ order: AfterRestart) async throws {
        let model = TaskScriptModel()
        switch order {
        case .noticeFromRootInTransit:
            model.script("t1", [notice("c1"), notice("c2"), say("不该到")], holding: [2, 3])
        case .childResuming:
            model.script("t1", [notice("c1"), notice("c2"), say("不该到")], holding: [3])
        case .siblingCallsAfterStop:
            model.script("t1", [notice("c1"), say("不该到")], holding: [2])
        }
        model.script("c1", [say("不该到")], holding: [1])
        model.script("c2", [say("不该到")])
        let latch = DispatchLatch()
        let rig = try await restarted(model, gate: { point, taskID in
            if order == .childResuming, point == .beforeResumeCheck, taskID == "c2" { await latch.wait() }
        })
        let pool = rig.rig.pool
        let signal = rig.rig.signal
        latch.onArrive = { signal.fire() }
        await mainSays(rig, "task.desktop.notice", "t1")
        try await rig.until { model.requests("c1").count == 1 && model.requests("t1").count >= 2 }
        switch order {
        case .noticeFromRootInTransit:
            await rig.rig.hub.disconnect("rewrite")
            model.release("t1", 2)
            try await rig.until { model.requests("t1").count == 3 }
            pool.stopFromCard(taskID: "t1")
            await rig.rig.hub.connect(WorkerAgentNode(id: "rewrite", pool: pool))
        case .childResuming:
            try await rig.until { latch.arrived }
            pool.stopFromCard(taskID: "t1")
            latch.open()
        case .siblingCallsAfterStop:
            pool.stopFromCard(taskID: "t1")
            _ = await pool.perform(toolCall("c2"), by: "c1")
        }
        try await rig.until { rig.column("t1") == .stopped && rig.column("c1") == .stopped }
        try await settle(rig)
        #expect(model.requests("c2").isEmpty && rig.rig.board.card(taskID: "c2")?.round == 1)
        #expect(rig.rig.board.rejections.isEmpty, "\(rig.rig.board.rejections)")
    }

    @Test("重启后主 Agent 停根,停得到叫起来的下级")
    func mainStopsAfterRestart() async throws {
        let model = TaskScriptModel()
        model.script("t1", [notice("c1"), say("不该到")], holding: [2])
        model.script("c1", [say("不该到")], holding: [1])
        let rig = try await restarted(model)
        await mainSays(rig, "task.desktop.notice", "t1")
        try await rig.until { model.requests("c1").count == 1 && model.requests("t1").count == 2 }
        await rig.rig.hub.receive(SourceEvent(id: "s", type: "task.desktop.stop", subject: "t1"), from: "main")
        try await rig.until { rig.column("t1") == .stopped && rig.column("c1") == .stopped }
    }

    @Test("看板上记成自己派出自己:卡上停照样停得完")
    func selfParented() async throws {
        let model = TaskScriptModel()
        model.script("t1", [say("不该到")], holding: [1])
        let rig = try await DispatchRig.make(model)
        await rig.rig.hub.receive(SourceEvent(id: "d", type: "task.rewrite", subject: "t1",
                                              body: .object(["instruction": .string("甲"), "by": .string("t1")])), from: "main")
        try await rig.until { model.requests("t1").count == 1 }
        #expect(rig.rig.board.spawnedByParent() == ["t1": ["t1"]])
        rig.rig.pool.stopFromCard(taskID: "t1")
        try await rig.until { rig.column("t1") == .stopped }
    }

    @Test("同级捎话还在路上、发话的刚做完:这时停根,话到了也不开一轮")
    func siblingNoticeInTransit() async throws {
        let model = TaskScriptModel()
        model.script("t1", [send("甲"), send("乙"), say("等它"), say("收口")])
        model.script("c1", [say("第一版"), say("第二版")])
        model.script("c2", [notice("c1"), say("好")], holding: [1])
        let rig = try await DispatchRig.make(model)
        let pool = rig.rig.pool
        await rig.dispatch("t1")
        try await rig.done("c1")
        // c2 的派活也送到了才断开:断得早了它根本开不了工
        try await rig.until { model.requests("c2").count == 1 }
        await rig.rig.hub.disconnect("rewrite")
        model.release("c2", 1)
        try await rig.done("c2")
        try await rig.done("t1")
        await pool.drainEmits()
        #expect(pool.outstanding("t1") == 0)
        pool.stopFromCard(taskID: "t1")
        await rig.rig.hub.connect(WorkerAgentNode(id: "rewrite", pool: pool))
        try await rig.until { !rig.events("task.undelivered").isEmpty }
        try await settle(rig)
        #expect(model.requests("c1").count == 1 && rig.rig.board.card(taskID: "c1")?.round == 1)
    }
}
