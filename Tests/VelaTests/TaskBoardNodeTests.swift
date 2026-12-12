import Foundation
import Testing
import EventCore
@testable import TaskBoard
@testable import Vela

/// 任务看板接进 EventHub(ADR-0024 第 6 节第 5 步验收):用测试直接发任务事件。
@Suite("TaskBoardNode")
struct TaskBoardNodeTests {
    private func tempURL(_ ext: String) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("vela-taskboard-\(UUID().uuidString).\(ext)")
    }

    private func eventually(timeout: Duration = .seconds(5), _ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    private func event(_ id: String, _ type: String, _ taskID: String, _ body: [String: JSON] = [:]) -> SourceEvent {
        SourceEvent(id: id, type: type, subject: taskID, body: .object(body))
    }

    /// 一件做到一半的任务:派活 → 开工 → 一步
    private func sendHalfDone(_ hub: EventHub, _ taskID: String) async {
        await hub.receive(event("\(taskID)-d", "task.desktop", taskID, ["instruction": .string("打开备忘录")]), from: "main")
        await hub.receive(event("\(taskID)-p1", "task.progress", taskID, ["phase": .string("start")]), from: "desktop")
        await hub.receive(event("\(taskID)-p2", "task.progress", taskID,
                                ["phase": .string("step"), "tool": .string("click"), "note": .string("点了新建")]), from: "desktop")
    }

    @Test("内建默认表通过校验:看板吃 task.*,组装根声明产出 task.failed")
    func builtinRoutesValidate() {
        let problems = RouteValidator.validate(BuiltinRoutes.table)
        #expect(problems.filter { $0.severity == .error }.isEmpty, "\(problems)")
        #expect(BuiltinRoutes.table.targets(forType: "task.desktop.notice", source: "main") == ["board"])
        #expect(BuiltinRoutes.table.targets(forType: "task.failed", source: "app") == ["board"])
    }

    @Test("经 EventHub 发任务事件:建卡、走列、添经手,经手与事件日志对得上")
    func liveEventsDriveBoard() async throws {
        let store = EventStore.inMemory()
        let hub = EventHub(store: store, routes: BuiltinRoutes.table)
        let board = TaskBoard()
        await TaskBoardStartup.run(hub: hub, board: board, onProblem: { _ in })
        await sendHalfDone(hub, "t1")
        await hub.receive(event("n1", "task.desktop.notice", "t1", ["text": .string("顺便存一下")]), from: "main")
        await hub.receive(event("p3", "task.progress", "t1", ["phase": .string("approvalPending")]), from: "desktop")
        await hub.receive(event("p4", "task.progress", "t1", ["phase": .string("approvalSettled")]), from: "desktop")
        await hub.receive(event("c1", "task.completed", "t1", ["conclusion": .string("建好了"), "journalID": .string("j1")]),
                          from: "desktop")
        await hub.receive(event("s1", "task.desktop.stop", "t1"), from: "main")
        await hub.receive(event("u1", "task.undelivered", "t1"), from: "desktop")
        #expect(await eventually { board.card(taskID: "t1")?.handlings.count == 9 })
        let final = try #require(board.card(taskID: "t1"))
        #expect(final.column == .completed)
        #expect(final.handlings.first == TaskHandling(seq: 1, actor: "main", at: final.dispatchedAt!, action: .moved(to: .dispatched)))
        #expect(final.handlings.map(\.action) == [
            .moved(to: .dispatched), .moved(to: .running), .stepped, .notice,
            .moved(to: .awaitingApproval), .moved(to: .running), .moved(to: .completed), .stop, .undelivered,
        ])
        // 经手与事件日志逐条对得上:序号、来源、收到时刻
        let logged = try store.events(ofType: "task.*").events.filter { $0.subject == "t1" }
        #expect(logged.count == 9)
        #expect(final.handlings.map(\.seq) == logged.map(\.seq))
        #expect(final.handlings.map(\.actor) == logged.map(\.source))
        #expect(final.handlings.map(\.at) == logged.map(\.recordedAt))
    }

    @Test("套不上的事件:适配器抛错,hub 把这条投递记「出错」,后面照常")
    func mismatchMarksDeliveryFailed() async throws {
        let store = EventStore.inMemory()
        let hub = EventHub(store: store, routes: BuiltinRoutes.table)
        let board = TaskBoard()
        await TaskBoardStartup.run(hub: hub, board: board, onProblem: { _ in })
        let ghost = try #require(await hub.receive(event("g", "task.progress", "ghost", ["phase": .string("start")]), from: "desktop"))
        await hub.receive(event("d", "task.desktop", "t1", ["instruction": .string("x")]), from: "main")
        #expect(await eventually { board.card(taskID: "t1") != nil })
        #expect(await eventually {
            (try? store.deliveries(for: "board", states: [.failed]).map(\.seq)) == [ghost.seq]
        })
    }

    @Test("重启:补发没跑完的任务的失败事件,看板从头重放——卡留着已走的步骤,进「失败」")
    func restartReissuesAndReplays() async throws {
        let url = tempURL("sqlite")
        defer { try? FileManager.default.removeItem(at: url) }
        // 上一个进程:两件任务,一件做完、一件做到一半就「崩」了
        do {
            let hub = EventHub(store: try EventStore(url: url), routes: BuiltinRoutes.table)
            let board = TaskBoard()
            await TaskBoardStartup.run(hub: hub, board: board, onProblem: { _ in })
            await hub.receive(event("done-d", "task.desktop", "done", ["instruction": .string("x")]), from: "main")
            await hub.receive(event("done-c", "task.completed", "done", ["conclusion": .string("好了")]), from: "desktop")
            await sendHalfDone(hub, "half")
            #expect(await eventually { board.card(taskID: "half")?.steps.count == 1 })
            await hub.disconnect(TaskBoardNode.nodeID)
        }
        // 这一个进程:新的日志库连接、新的看板
        let store = try EventStore(url: url)
        let hub = EventHub(store: store, routes: BuiltinRoutes.table)
        let board = TaskBoard()
        let reissued = await TaskBoardStartup.run(hub: hub, board: board, onProblem: { _ in })
        #expect(reissued == ["half"])
        #expect(await eventually { board.card(taskID: "half")?.column == .failed })
        let half = try #require(board.card(taskID: "half"))
        #expect(half.failureReason == .processRestart)
        #expect(half.steps.map(\.tool) == ["click"])
        #expect(half.worker == "desktop")
        #expect(half.handlings.last?.actor == BuiltinRoutes.appSource)
        #expect(half.handlings.last!.seq > store.startupBoundary)
        #expect(board.card(taskID: "done")?.column == .completed)
        #expect(board.rejections.isEmpty)
        // 再启动一次:已有失败结果,不再补发
        let again = await TaskBoardStartup.run(hub: EventHub(store: try EventStore(url: url), routes: BuiltinRoutes.table),
                                               board: TaskBoard(), onProblem: { _ in })
        #expect(again.isEmpty)
    }

    @Test("导出一段事件成文件喂给新看板,卡上的状态与当时逐项相同")
    func exportedEventsReproduceBoard() async throws {
        let store = EventStore.inMemory()
        let hub = EventHub(store: store, routes: BuiltinRoutes.table)
        let live = TaskBoard()
        await TaskBoardStartup.run(hub: hub, board: live, onProblem: { _ in })
        await sendHalfDone(hub, "a")
        await hub.receive(event("b-d", "task.desktop", "b", ["instruction": .string("y")]), from: "main")
        await hub.receive(event("b-f", "task.failed", "b", ["reason": .string("stopped")]), from: "desktop")
        await hub.receive(event("x", "task.progress", "nobody", ["phase": .string("start")]), from: "desktop")
        let last = try #require(try store.events(ofType: "task.*").events.last?.seq)
        #expect(await eventually { live.rejections.count == 1 && live.card(taskID: "b")?.column == .stopped })
        let file = tempURL("jsonl")
        defer { try? FileManager.default.removeItem(at: file) }
        try store.export(seqs: 1...last, to: file)
        let replayed = TaskBoard()
        let exported = try EventStore.readExport(file)
        #expect(exported.unreadable.isEmpty)
        let rejections = replayed.replay(exported.events.map(TaskBoardEvent.init))
        #expect(replayed.allCards == live.allCards)
        #expect(rejections == live.rejections)
    }

    @Test("没跑完的任务号:有 task.<kind>、没有完成或失败;没送到不算结果")
    func unfinishedTaskQuery() async throws {
        let store = EventStore.inMemory()
        let hub = EventHub(store: store, routes: BuiltinRoutes.table)
        await hub.receive(event("1", "task.desktop", "a", ["instruction": .string("x")]), from: "main")
        await hub.receive(event("2", "task.research", "b", ["instruction": .string("x")]), from: "main")
        await hub.receive(event("3", "task.desktop", "c", ["instruction": .string("x")]), from: "main")
        await hub.receive(event("4", "task.completed", "a"), from: "desktop")
        await hub.receive(event("5", "task.undelivered", "b"), from: "research")
        await hub.receive(event("6", "task.failed", "orphan", ["reason": .string("error")]), from: "desktop")
        #expect(UnfinishedTasks.find(in: try store.events(ofType: "task.*")) == ["b", "c"])
    }
}
