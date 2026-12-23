import Foundation
import GRDB
import Testing
import TestTempRoot
@testable import EventCore
@testable import TaskBoard
@testable import Vela

/// 收集问题回调
final class ProblemBox: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [EventCoreProblem] = []
    var handler: EventHub.ProblemHandler { { [self] problem in lock.withLock { items.append(problem) } } }
    var all: [EventCoreProblem] { lock.withLock { items } }
}

/// 任务看板接进 EventHub(ADR-0024 第 6 节第 5 步验收):用测试直接发任务事件。
@MainActor
@Suite("TaskBoardNode", .timeLimit(.minutes(1)))
struct TaskBoardNodeTests {
    private func tempURL(_ ext: String) -> URL {
        TestTempRoot.url.appendingPathComponent("vela-taskboard-\(UUID().uuidString).\(ext)")
    }

    /// 哨兵:一条新派活(任务号 sentinel)。看板节点的投递按序号逐条交,它建了卡就说明它之前的都处理完了
    private func sendSentinel(_ hub: EventHub) async {
        await hub.receive(event("sentinel-d", "task.desktop", "sentinel", ["instruction": .string("哨兵")]), from: "main")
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
        #expect(BuiltinRoutes.table.targets(forType: "task.desktop.notice", source: "main").contains("board"))
        #expect(BuiltinRoutes.table.targets(forType: "task.failed", source: "app").contains("board"))
    }

    @Test("经 EventHub 发任务事件:建卡、走列、添经手,经手与事件日志对得上")
    func liveEventsDriveBoard() async throws {
        let store = EventStore.inMemory()
        let hub = EventHub(store: store, routes: BuiltinRoutes.table)
        let board = TaskLedger(appSource: BuiltinRoutes.appSource)
        let signal = ChangeSignal()
        signal.watch(board)
        await TaskBoardStartup.run(hub: hub, board: board, onProblem: { _ in })
        await sendHalfDone(hub, "t1")
        await hub.receive(event("n1", "task.desktop.notice", "t1", ["text": .string("顺便存一下")]), from: "main")
        await hub.receive(event("p3", "task.progress", "t1", ["phase": .string("approvalPending")]), from: "desktop")
        await hub.receive(event("p4", "task.progress", "t1", ["phase": .string("approvalSettled")]), from: "desktop")
        await hub.receive(event("c1", "task.completed", "t1", ["conclusion": .string("建好了"), "journalID": .string("j1")]),
                          from: "desktop")
        await hub.receive(event("s1", "task.desktop.stop", "t1"), from: "main")
        await hub.receive(event("u1", "task.undelivered", "t1"), from: "desktop")
        try await signal.until { board.card(taskID: "t1")?.handlings.count == 9 }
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
        let board = TaskLedger(appSource: BuiltinRoutes.appSource)
        let signal = ChangeSignal()
        signal.watch(board)
        signal.watch(store)
        await TaskBoardStartup.run(hub: hub, board: board, onProblem: { _ in })
        let ghost = try #require(await hub.receive(event("g", "task.progress", "ghost", ["phase": .string("start")]), from: "desktop"))
        await hub.receive(event("d", "task.desktop", "t1", ["instruction": .string("x")]), from: "main")
        try await signal.until { board.card(taskID: "t1") != nil }
        try await signal.until { (try? store.deliveries(for: "board", states: [.failed]).map(\.seq)) == [ghost.seq] }
    }

    @Test("重启:补发没跑完的任务的失败事件,看板从头重放——卡留着已走的步骤,进「失败」")
    func restartReissuesAndReplays() async throws {
        let url = tempURL("sqlite")
        defer { try? FileManager.default.removeItem(at: url) }
        // 上一个进程:两件任务,一件做完、一件做到一半就「崩」了
        do {
            let hub = EventHub(store: try EventStore(url: url), routes: BuiltinRoutes.table)
            let board = TaskLedger(appSource: BuiltinRoutes.appSource)
            let signal = ChangeSignal()
            signal.watch(board)
            await TaskBoardStartup.run(hub: hub, board: board, onProblem: { _ in })
            await hub.receive(event("done-d", "task.desktop", "done", ["instruction": .string("x")]), from: "main")
            await hub.receive(event("done-c", "task.completed", "done", ["conclusion": .string("好了")]), from: "desktop")
            await sendHalfDone(hub, "half")
            try await signal.until { board.card(taskID: "half")?.steps.count == 1 }
            await hub.disconnect(TaskBoardNode.nodeID)
        }
        // 这一个进程:新的日志库连接、新的看板
        let store = try EventStore(url: url)
        let hub = EventHub(store: store, routes: BuiltinRoutes.table)
        let board = TaskLedger(appSource: BuiltinRoutes.appSource)
        let reissued = await TaskBoardStartup.run(hub: hub, board: board, onProblem: { _ in })
        #expect(reissued.reissued == ["half"])
        // run 等到重放完成才返回:不用轮询,卡已经重建好
        #expect(board.card(taskID: "half")?.column == .failed)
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
                                               board: TaskLedger(appSource: BuiltinRoutes.appSource), onProblem: { _ in })
        #expect(again.reissued.isEmpty)
    }

    @Test("导出一段事件成文件喂给新看板,卡上的状态与当时逐项相同")
    func exportedEventsReproduceBoard() async throws {
        let store = EventStore.inMemory()
        let hub = EventHub(store: store, routes: BuiltinRoutes.table)
        let live = TaskLedger(appSource: BuiltinRoutes.appSource)
        let signal = ChangeSignal()
        signal.watch(live)
        signal.watch(store) // 套不上的那条不推卡,但随后记「出错」会推日志库的通知
        await TaskBoardStartup.run(hub: hub, board: live, onProblem: { _ in })
        await sendHalfDone(hub, "a")
        await hub.receive(event("b-d", "task.desktop", "b", ["instruction": .string("y")]), from: "main")
        await hub.receive(event("b-f", "task.failed", "b", ["reason": .string("stopped")]), from: "desktop")
        await hub.receive(event("x", "task.progress", "nobody", ["phase": .string("start")]), from: "desktop")
        let last = try #require(try store.events(ofType: "task.*").events.last?.seq)
        try await signal.until { live.rejections.count == 1 && live.card(taskID: "b")?.column == .stopped }
        let file = tempURL("jsonl")
        defer { try? FileManager.default.removeItem(at: file) }
        try store.export(seqs: 1...last, to: file)
        let replayed = TaskLedger(appSource: BuiltinRoutes.appSource)
        let exported = try EventStore.readExport(file)
        #expect(exported.unreadable.isEmpty)
        let rejections = replayed.replay(exported.events.map(TaskBoardEvent.init))
        #expect(replayed.allCards == live.allCards)
        #expect(rejections == live.rejections)
    }

    /// 上一个进程:往文件日志库里写一段事件(看板不一定接着),然后放下
    private func previousProcess(_ url: URL, connectBoard: Bool, _ body: (EventHub) async -> Void) async throws {
        let hub = EventHub(store: try EventStore(url: url), routes: BuiltinRoutes.table)
        if connectBoard { await TaskBoardStartup.run(hub: hub, board: TaskLedger(appSource: BuiltinRoutes.appSource), onProblem: { _ in }) }
        await body(hub)
        await hub.disconnect(TaskBoardNode.nodeID)
    }

    @Test("只补发上次留下的:启动界线之后本次新写的派活不算没跑完")
    func reissueOnlyBeforeStartupBoundary() async throws {
        let url = tempURL("sqlite")
        defer { try? FileManager.default.removeItem(at: url) }
        try await previousProcess(url, connectBoard: false) { hub in
            await hub.receive(event("old-d", "task.desktop", "old", ["instruction": .string("x")]), from: "main")
        }
        let store = try EventStore(url: url)
        let hub = EventHub(store: store, routes: BuiltinRoutes.table)
        let fresh = try #require(await hub.receive(event("new-d", "task.desktop", "new", ["instruction": .string("y")]), from: "main"))
        #expect(fresh.seq > store.startupBoundary)
        #expect(try UnfinishedTasks.find(in: store).map(\.taskID) == ["old"])
        let board = TaskLedger(appSource: BuiltinRoutes.appSource)
        let outcome = await TaskBoardStartup.run(hub: hub, board: board, onProblem: { _ in })
        #expect(outcome.reissued == ["old"])
        #expect(board.card(taskID: "old")?.column == .failed)
        #expect(board.card(taskID: "new")?.column == .dispatched)
    }

    @Test("上次留下的待取投递:重放时只交一次,不重复建卡,交完记「已取」")
    func pendingDeliveriesReplayedOnce() async throws {
        let url = tempURL("sqlite")
        defer { try? FileManager.default.removeItem(at: url) }
        try await previousProcess(url, connectBoard: false) { hub in
            await hub.receive(event("d", "task.desktop", "t1", ["instruction": .string("x")]), from: "main")
            await hub.receive(event("c", "task.completed", "t1", ["conclusion": .string("好了")]), from: "desktop")
        }
        let store = try EventStore(url: url)
        #expect(try store.deliveries(for: TaskBoardNode.nodeID, states: [.pending]).count == 2)
        let hub = EventHub(store: store, routes: BuiltinRoutes.table)
        let board = TaskLedger(appSource: BuiltinRoutes.appSource)
        let signal = ChangeSignal()
        signal.watch(board)
        signal.watch(store)
        let outcome = await TaskBoardStartup.run(hub: hub, board: board, onProblem: { _ in })
        #expect(outcome.reissued.isEmpty)
        #expect(outcome.rejections.isEmpty)
        #expect(board.allCards.count == 1)
        #expect(board.card(taskID: "t1")?.handlings.count == 2)
        try await signal.until { (try? store.deliveries(for: TaskBoardNode.nodeID, states: [.pending]).isEmpty) == true }
        // 接着取那一轮也走完:送一条哨兵,投递按先后逐条交,哨兵建了卡,它之前的都已处理完——仍然只有两笔经手
        await sendSentinel(hub)
        try await signal.until { board.card(taskID: "sentinel") != nil }
        #expect(board.card(taskID: "t1")?.handlings.count == 2)
        #expect(board.rejections.isEmpty)
    }

    @Test("重放途中有新事件写进来:新旧都只处理一次,不重复、不漏")
    func newEventsDuringReplay() async throws {
        let url = tempURL("sqlite")
        defer { try? FileManager.default.removeItem(at: url) }
        let oldCount = 300
        try await previousProcess(url, connectBoard: true) { hub in
            for index in 0..<oldCount {
                await hub.receive(event("o\(index)-d", "task.desktop", "o\(index)", ["instruction": .string("x")]), from: "main")
                await hub.receive(event("o\(index)-c", "task.completed", "o\(index)"), from: "desktop")
            }
        }
        let hub = EventHub(store: try EventStore(url: url), routes: BuiltinRoutes.table)
        let board = TaskLedger(appSource: BuiltinRoutes.appSource)
        let signal = ChangeSignal()
        signal.watch(board)
        async let startup = TaskBoardStartup.run(hub: hub, board: board, onProblem: { _ in })
        let newCount = 50
        for index in 0..<newCount {
            await hub.receive(event("n\(index)-d", "task.desktop", "n\(index)", ["instruction": .string("y")]), from: "main")
        }
        let outcome = await startup
        #expect(outcome.reissued.isEmpty)
        // 哨兵排在新旧事件之后:它建了卡,之前的都已处理完,再断言没有重复、没有多出的
        await sendSentinel(hub)
        try await signal.until { board.card(taskID: "sentinel") != nil }
        #expect(board.rejections.isEmpty)
        #expect(board.allCards.count == oldCount + newCount + 1)
        #expect(board.allCards.filter { $0.taskID.hasPrefix("o") }.allSatisfy { $0.column == .completed && $0.handlings.count == 2 })
        #expect(board.allCards.filter { $0.taskID.hasPrefix("n") }.allSatisfy { $0.column == .dispatched && $0.handlings.count == 1 })
    }

    @Test("重放中途投递状态写不进:run 照样返回,标「重放未完成」并报错")
    func replayInterruptedStillReturns() async throws {
        let url = tempURL("sqlite")
        defer { try? FileManager.default.removeItem(at: url) }
        try await previousProcess(url, connectBoard: false) { hub in
            await hub.receive(event("d", "task.desktop", "t1", ["instruction": .string("x")]), from: "main")
            await hub.receive(event("c", "task.completed", "t1"), from: "desktop")
        }
        let store = try EventStore(url: url)
        try await store.db.write {
            try $0.execute(sql: "CREATE TRIGGER fail_mark BEFORE UPDATE ON delivery BEGIN SELECT RAISE(ABORT, 'injected'); END")
        }
        let problems = ProblemBox()
        let outcome = await TaskBoardStartup.run(hub: EventHub(store: store, routes: BuiltinRoutes.table),
                                                 board: TaskLedger(appSource: BuiltinRoutes.appSource), onProblem: problems.handler)
        #expect(!outcome.replayCompleted)
        #expect(problems.all.contains { $0.severity == .error && $0.message.contains("没能重放完") })
    }

    @Test("最后一条投递读不出:重放照样走完,run 返回")
    func unreadableLastDeliveryStillCompletes() async throws {
        let url = tempURL("sqlite")
        defer { try? FileManager.default.removeItem(at: url) }
        try await previousProcess(url, connectBoard: true) { hub in
            await hub.receive(event("d", "task.desktop", "t1", ["instruction": .string("x")]), from: "main")
            await hub.receive(event("c", "task.completed", "t1"), from: "desktop")
            await hub.receive(event("n", "task.desktop.notice", "t1", ["text": .string("晚到的话")]), from: "main")
        }
        let store = try EventStore(url: url)
        try await store.db.write { try $0.execute(sql: "UPDATE event SET body = '{' WHERE seq = 3") }
        let board = TaskLedger(appSource: BuiltinRoutes.appSource)
        let outcome = await TaskBoardStartup.run(hub: EventHub(store: store, routes: BuiltinRoutes.table),
                                                 board: board, onProblem: { _ in })
        #expect(outcome.replayCompleted)
        #expect(outcome.reissued.isEmpty)
        #expect(board.card(taskID: "t1")?.column == .completed)
        #expect(board.card(taskID: "t1")?.handlings.count == 2)
    }

    @Test("重放跳过的汇总:只弹上次提示过之后新出现的;日志库换过就从头算")
    func rejectionSummaryOnlyFresh() {
        let rejections = [3, 9, 12].map { TaskBoardRejection(seq: $0, reason: "x") }
        let first = TaskBoardStartup.rejectionSummary(rejections, notifiedThrough: 0, logBoundary: 20)
        #expect(first.problem?.severity == .error)
        #expect(first.problem?.message.contains("3 条") == true)
        #expect(first.notifiedThrough == 12)
        let again = TaskBoardStartup.rejectionSummary(rejections, notifiedThrough: 12, logBoundary: 20)
        #expect(again.problem == nil)
        #expect(again.notifiedThrough == 12)
        let later = TaskBoardStartup.rejectionSummary(rejections + [TaskBoardRejection(seq: 15, reason: "y")],
                                                      notifiedThrough: 12, logBoundary: 20)
        #expect(later.problem?.message.contains("1 条") == true)
        #expect(later.notifiedThrough == 15)
        let reset = TaskBoardStartup.rejectionSummary([TaskBoardRejection(seq: 2, reason: "z")], notifiedThrough: 12, logBoundary: 5)
        #expect(reset.problem != nil)
        #expect(reset.notifiedThrough == 2)
    }

    @Test("没跑完的任务号:有 task.<kind>、没有完成或失败;没送到不算结果")
    func unfinishedTaskQuery() async throws {
        let store = EventStore.inMemory()
        // 默认表只有 desktop 一种活:另加一种 research,主 Agent 的声明里也要能产出它
        var routes = BuiltinRoutes.table
        routes.nodes["main"]?.produces.append("task.research")
        let hub = EventHub(store: store, routes: routes)
        await hub.receive(event("1", "task.desktop", "a", ["instruction": .string("x")]), from: "main")
        await hub.receive(event("2", "task.research", "b", ["instruction": .string("x")]), from: "main")
        await hub.receive(event("3", "task.desktop", "c", ["instruction": .string("x")]), from: "main")
        await hub.receive(event("4", "task.completed", "a"), from: "desktop")
        await hub.receive(event("5", "task.undelivered", "b"), from: "research")
        await hub.receive(event("6", "task.failed", "orphan", ["reason": .string("error")]), from: "desktop")
        #expect(UnfinishedTasks.find(in: try store.events(ofType: "task.*")).map(\.taskID) == ["b", "c"])
    }
}
