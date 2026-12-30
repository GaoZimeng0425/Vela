import Foundation
import Session
import TaskBoard
import Testing
@testable import EventCore
@testable import Vela

/// 防睡保跑(ADR-0017 第 5 条前半句):主 Agent 在跑一轮或看板上有在途任务时持一个「阻止系统空闲睡眠」
/// 的断言,全部结束立刻放。断言底座给假的,不真的建
@MainActor
@Suite("PowerAssertion", .timeLimit(.minutes(5)))
struct PowerAssertionTests {
    typealias Model = WorkerAgentPoolTests.Model

    /// 记下建、放次数的假断言;`fails` = 建一律失败。建成了或放掉时发信号,给等待用
    final class FakeAssertion: PowerAsserting {
        private(set) var created = 0
        private(set) var released = 0
        var fails = false
        var onChange: (() -> Void)?

        func acquire() -> UInt32? {
            guard !fails else { return nil }
            created += 1
            onChange?()
            return UInt32(created)
        }

        func release(_ assertion: UInt32) {
            released += 1
            onChange?()
        }
    }

    private struct Rig {
        let board: TaskLedger
        let main: MainAgentRunner
        let agents: AgentAssembly
        let signal: ChangeSignal

        /// 等到条件成立(见 `ChangeSignal`):看板、断言一变就发信号
        @MainActor func until(_ condition: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async throws {
            try await signal.until(condition, sourceLocation: sourceLocation)
        }
    }

    private func makeRig(main model: Model, assertion: FakeAssertion) async throws -> Rig {
        let hub = EventHub(store: .inMemory(), routes: BuiltinRoutes.table)
        let board = TaskLedger(appSource: BuiltinRoutes.appSource)
        let signal = ChangeSignal()
        signal.watch(board)
        assertion.onChange = { signal.fire() }
        let feed = ChatFeed()
        let sessions = AgentSessions()
        let tools = AgentAssembly.mainTools(routes: BuiltinRoutes.table, board: board)
        let main = MainAgentRunner(profile: .main, model: model, tools: tools, status: AgentAssemblyTests.Panel(),
                                   sessions: sessions, feed: feed, context: InFlightTasksContext(board: board))
        let agents = AgentAssembly(.init(hub: hub, board: board, feed: feed, main: main, tools: tools, workers: [],
                                         approvals: TaskCardApprover(), sessions: sessions, releasePointing: { _ in },
                                         power: PowerAssertionKeeper(asserting: assertion)))
        await agents.start(after: Task { await TaskBoardStartup.run(hub: hub, board: board, onProblem: { _ in }) })
        return Rig(board: board, main: main, agents: agents, signal: signal)
    }

    /// 一条看板事件(时刻随手编:看板不看时钟,时刻从事件来)
    private func event(_ seq: Int, _ type: String, _ taskID: String, from source: String = "main",
                       body: String = "{}") -> TaskBoardEvent {
        TaskBoardEvent(seq: seq, type: type, subject: taskID, source: source, recordedAt: 1_765_500_000 + Double(seq),
                       body: Data(body.utf8))
    }

    @Test("全空闲从头到尾不持;一件在途持一个,两件重叠仍是一个;全部结束放掉")
    func holdsWhileTasksInFlight() async throws {
        let fake = FakeAssertion()
        let rig = try await makeRig(main: Model([WorkerAgentPoolTests.say("好")]), assertion: fake)
        #expect(fake.created == 0)
        try rig.board.apply(event(1, "task.desktop", "t-1", body: #"{"instruction":"建备忘录"}"#))
        try await rig.until { fake.created == 1 }
        // 第二件派下来:还持着原来那一个,不重建、不放
        try rig.board.apply(event(2, "task.research", "t-2", body: #"{"instruction":"查资料"}"#))
        try await rig.until { rig.board.card(taskID: "t-2")?.column == .dispatched }
        #expect(fake.created == 1)
        try rig.board.apply(event(3, "task.completed", "t-1", body: #"{"conclusion":"建好了"}"#))
        try await rig.until { rig.board.card(taskID: "t-1")?.column == .completed }
        #expect(fake.released == 0)
        // 全部结束:放掉
        try rig.board.apply(event(4, "task.completed", "t-2", body: #"{"conclusion":"查完了"}"#))
        try await rig.until { fake.released == 1 }
    }

    @Test("等放行的任务算在途:卡停在放行上,断言照持")
    func holdsWhileAwaitingApproval() async throws {
        let fake = FakeAssertion()
        let rig = try await makeRig(main: Model([WorkerAgentPoolTests.say("好")]), assertion: fake)
        try rig.board.apply(event(1, "task.desktop", "t-1", body: #"{"instruction":"建备忘录"}"#))
        try rig.board.apply(event(2, "task.progress", "t-1", from: "desktop", body: #"{"phase":"start"}"#))
        try rig.board.apply(event(3, "task.progress", "t-1", from: "desktop", body: #"{"phase":"approvalPending"}"#))
        try await rig.until { rig.board.card(taskID: "t-1")?.column == .awaitingApproval }
        try await rig.until { fake.created == 1 }
        #expect(fake.released == 0)
    }

    @Test("主 Agent 一轮在跑就持;这轮收尾、没有别的在途,放掉")
    func holdsWhileMainRuns() async throws {
        let fake = FakeAssertion()
        let rig = try await makeRig(main: Model([WorkerAgentPoolTests.say("好")]), assertion: fake)
        rig.main.receive(MainAgentInput.person(id: "event:1", source: .text, transcript: "你好"))
        try await rig.until { fake.created == 1 }
        await rig.main.settle()
        try await rig.until { fake.released == 1 }
    }

    @Test("建断言失败不影响任务:任务照样派、照样完,不持也不放没有的;之后再试建得上")
    func failedAcquisitionKeepsTasksRunning() async throws {
        let fake = FakeAssertion()
        fake.fails = true
        let rig = try await makeRig(main: Model([WorkerAgentPoolTests.say("好")]), assertion: fake)
        try rig.board.apply(event(1, "task.desktop", "t-1", body: #"{"instruction":"建备忘录"}"#))
        try rig.board.apply(event(2, "task.completed", "t-1", body: #"{"conclusion":"建好了"}"#))
        try await rig.until { rig.board.card(taskID: "t-1")?.column == .completed }
        #expect(fake.created == 0 && fake.released == 0)
        fake.fails = false
        try rig.board.apply(event(3, "task.desktop", "t-2", body: #"{"instruction":"再建一条"}"#))
        try await rig.until { fake.created == 1 }
    }

    @Test("应用退出时放掉:持着的断言退出前放,已放的不重复放")
    func releasesOnExit() async throws {
        let fake = FakeAssertion()
        let rig = try await makeRig(main: Model([WorkerAgentPoolTests.say("好")]), assertion: fake)
        try rig.board.apply(event(1, "task.desktop", "t-1", body: #"{"instruction":"建备忘录"}"#))
        try await rig.until { fake.created == 1 }
        rig.agents.releasePowerForExit()
        #expect(fake.released == 1)
        rig.agents.releasePowerForExit()
        #expect(fake.released == 1)
    }

    // MARK: - 持有者本身

    @Test("持有者:同一段时间只持一个,反复不重建;全空闲放掉,退出放不掉没有的")
    func keeperHoldsOneAcrossFlapping() {
        let fake = FakeAssertion()
        let keeper = PowerAssertionKeeper(asserting: fake)
        keeper.setActive(true)
        keeper.setActive(true) // 已持:不再建
        #expect(fake.created == 1)
        keeper.setActive(false)
        keeper.setActive(true) // 真放掉了才再建
        #expect(fake.created == 2 && fake.released == 1)
        keeper.setActive(false)
        keeper.setActive(false) // 没持着:重复放不计
        #expect(fake.released == 2)
        keeper.releaseForExit()
        #expect(fake.released == 2)
    }

    @Test("持有者:建失败不持,也不放没有的;下次再试建得上")
    func keeperRetriesAfterFailedAcquisition() {
        let fake = FakeAssertion()
        fake.fails = true
        let keeper = PowerAssertionKeeper(asserting: fake)
        keeper.setActive(true)
        #expect(fake.created == 0)
        keeper.setActive(false)
        #expect(fake.released == 0)
        fake.fails = false
        keeper.setActive(true)
        #expect(fake.created == 1)
    }
}
