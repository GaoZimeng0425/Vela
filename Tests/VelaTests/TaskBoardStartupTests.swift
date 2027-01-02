import Foundation
import GRDB
import StatusSurface
import Testing
import TestTempRoot
@testable import AgentCore
@testable import EventCore
@testable import Session
@testable import TaskBoard
@testable import Vela

/// 进程重启后补发的失败事件接在原任务那条链上(ADR-0024 4.6 第 6 条):主 Agent 被它叫醒后重派的任务,
/// 是谁起的照旧按原来那个入口事件认(ADR-0025 第 5 节)。两个「进程」共用一份日志库文件,各走一遍组装根的启动。
@MainActor
@Suite("TaskBoardStartup", .timeLimit(.minutes(5)))
struct TaskBoardStartupTests {
    typealias Model = WorkerAgentPoolTests.Model

    final class Panel: StatusPresenting {
        var gateChoices: GateChoices?
        private(set) var spoken: [String] = []
        func show(_ phase: SessionPhase) { if case .speaking(let text) = phase { spoken.append(text) } }
        func showHeard(_ text: String?) {}
    }

    /// 一个「进程」
    struct Process {
        let store: EventStore
        let hub: EventHub
        let board: TaskLedger
        let approvals: TaskCardApprover
        let main: MainAgentRunner
        let agents: AgentAssembly
        let panel: Panel
        let outcome: TaskBoardStartup.Outcome
        let signal: ChangeSignal
    }

    private func tempURL() -> URL {
        TestTempRoot.url.appendingPathComponent("vela-restart-\(UUID().uuidString).sqlite")
    }

    /// 起一个进程:档位是「自动放行」
    private func launch(_ url: URL, main mainModel: Model, worker workerModel: Model) async throws -> Process {
        let store = try EventStore(url: url)
        let hub = EventHub(store: store, routes: BuiltinRoutes.table)
        let board = TaskLedger(appSource: BuiltinRoutes.appSource)
        let signal = ChangeSignal()
        signal.watch(board)
        mainModel.notify(signal)
        workerModel.notify(signal)
        let startup = Task { await TaskBoardStartup.run(hub: hub, board: board, onProblem: { _ in }) }
        let approvals = TaskCardApprover()
        signal.watch(approvals.$pending)
        let permissions = PermissionState(mode: .autoApprove)
        let workers = AgentProfile.builtinWorkers.map {
            WorkerAgentRunner(profile: $0, occupancy: ScreenOccupancy(), model: workerModel, tools: WorkerAgentPoolTests.Tools(),
                              sensors: WorkerAgentPoolTests.Screen(), approvals: approvals, permissions: permissions,
                              frontmostBundleID: { nil }, landing: { $0 })
        }
        let tools = AgentAssembly.mainTools(routes: BuiltinRoutes.table, board: board)
        let panel = Panel()
        let feed = ChatFeed()
        let sessions = AgentSessions()
        let main = MainAgentRunner(model: mainModel, tools: tools, status: panel, sessions: sessions, feed: feed,
                                   context: InFlightTasksContext(board: board))
        let agents = AgentAssembly(.init(hub: hub, board: board, feed: feed, main: main, tools: tools, workers: workers,
                                         approvals: approvals, sessions: sessions, releasePointing: { _ in }))
        await agents.start(after: startup)
        return Process(store: store, hub: hub, board: board, approvals: approvals, main: main, agents: agents, panel: panel,
                       outcome: await startup.value, signal: signal)
    }

    private static let script = AssistantMessage(
        text: "", calls: [ToolCall(id: "s", name: "run_script", args: ["command": "git push"])])

    /// 上一个进程:入口事件叫醒主 Agent,派出一件任务,开工后一直没做完,进程就没了。返回入口事件与那条派活
    private func crashMidTask(_ url: URL, entry: SourceEvent, from source: String) async throws
        -> (entry: SubscriberEvent, dispatch: SubscriberEvent) {
        let worker = Model([WorkerAgentPoolTests.say("不该到这")], holding: [1])
        let first = try await launch(url, main: Model([MainAgentNodeTests.dispatch("desktop", "查状态"), WorkerAgentPoolTests.say("派了")]),
                                     worker: worker)
        let received = try #require(await first.hub.receive(entry, from: source))
        try await first.signal.until { first.board.allCards.first?.column == .running && worker.requests.count == 1 }
        await first.main.settle()
        for node in await first.hub.connectedNodes { await first.hub.disconnect(node) }
        return (received, try #require(try first.store.events(ofType: "task.desktop").events.first))
    }

    /// 重启后的那个进程:主 Agent 被失败叫醒,重派同一件任务,干活 Agent 要跑一条命令。
    /// 走到重派的那件做完、或停在等放行为止
    private func restartAndRedispatch(_ url: URL) async throws -> Process {
        let main = Model([MainAgentNodeTests.dispatch("desktop", "接着查状态"), WorkerAgentPoolTests.say("重派了")])
        let process = try await launch(url, main: main, worker: Model([Self.script, WorkerAgentPoolTests.say("好了")]))
        try await process.signal.until {
            process.board.allCards.count == 2
                && [.completed, .awaitingApproval].contains(process.board.allCards[1].column)
        }
        await process.main.settle()
        return process
    }

    /// 收尾:还挂着的放行按拒绝答掉,不留等着的运行
    private func denyPending(_ process: Process) {
        for card in process.approvals.pending { process.approvals.answer(requestID: card.requestID, decision: .denied, from: .mac) }
    }

    private func typed() -> SourceEvent {
        SourceEvent(id: "k1", type: "input.typed", body: .object(["text": .string("查一下状态")]))
    }

    /// 四种入口:打字、语音、定时、Webhook
    private nonisolated static let entries: [(type: String, source: String)] = [
        ("input.typed", BuiltinRoutes.keyboardEntry), ("input.utterance", BuiltinRoutes.voiceEntry),
        ("schedule.daily", TriggerConfig.scheduleEntry), ("webhook.ci", TriggerConfig.webhookEntry),
    ]

    @Test("任务没跑完就重启:补发的失败接回原来那条链,重派的任务照常按档位,「自动放行」档下哪种来源起头的都不问",
          arguments: entries)
    func redispatchedTaskFollowsPermissions(type: String, source: String) async throws {
        let url = tempURL()
        let entry = SourceEvent(id: "k1", type: type, summary: "巡检",
                                body: .object(["text": .string("查一下状态"), "transcript": .string("查一下状态"),
                                               "name": .string("巡检"), "instruction": .string("查状态")]))
        let before = try await crashMidTask(url, entry: entry, from: source)

        let after = try await restartAndRedispatch(url)
        #expect(after.outcome.reissued == [before.dispatch.subject])
        #expect(after.approvals.pending.isEmpty)
        #expect(after.board.allCards.map(\.column) == [.failed, .completed])
        // 失败、重派的那件都在原来那条链上:失败接在原来那条派活之后
        let failed = try #require(try after.store.events(ofType: "task.failed").events.first)
        #expect(failed.source == BuiltinRoutes.appSource)
        #expect(failed.rootSeq == before.entry.seq && failed.hops == before.dispatch.hops + 1)
        #expect(try after.store.events(ofType: "task.desktop").events.map(\.rootSeq) == [before.entry.seq, before.entry.seq])
        // 主 Agent 转述这条失败时念不念,照旧按根事件:语音起头的念,别的不念
        if source == BuiltinRoutes.keyboardEntry || source == BuiltinRoutes.voiceEntry {
            #expect(after.panel.spoken.contains("重派了") == (type == "input.utterance"))
        }
        denyPending(after)
    }

    @Test("原来那句话在日志库里查不到了:失败照样补发,重派的任务照常按档位")
    func missingRootStillRedispatches() async throws {
        let url = tempURL()
        let before = try await crashMidTask(url, entry: typed(), from: BuiltinRoutes.keyboardEntry)
        let raw = try DatabaseQueue(path: url.path)
        try await raw.write { db in
            try db.execute(sql: "DELETE FROM delivery WHERE seq = ?", arguments: [before.entry.seq])
            try db.execute(sql: "DELETE FROM event WHERE seq = ?", arguments: [before.entry.seq])
        }

        let after = try await restartAndRedispatch(url)
        #expect(after.outcome.reissued == [before.dispatch.subject])
        #expect(after.board.allCards.map(\.column) == [.failed, .completed])
        #expect(after.approvals.pending.isEmpty)
        denyPending(after)
    }

    @Test("路由表停用时启动:先不补发,改好后那次启动照样补上")
    func disabledTableDefersReissue() async throws {
        let url = tempURL()
        do {
            let store = try EventStore(url: url)
            let root = try #require(try store.append(typed(), source: BuiltinRoutes.keyboardEntry, hops: 0, rootSeq: nil,
                                                     recordedAt: 1, targets: []))
            _ = try store.append(SourceEvent(id: "d", type: "task.desktop", subject: "left", body: .object(["instruction": .string("x")])),
                                 source: "main", hops: 1, rootSeq: root.seq, recordedAt: 2, targets: ["board"])
        }
        func start(_ table: RouteTable) async throws -> TaskBoardStartup.Outcome {
            let hub = EventHub(store: try EventStore(url: url), routes: table)
            return await TaskBoardStartup.run(hub: hub, board: TaskLedger(appSource: BuiltinRoutes.appSource), onProblem: { _ in })
        }
        #expect(try await start(.empty).reissued.isEmpty)
        #expect(try await start(BuiltinRoutes.table).reissued == ["left"])
    }

    @Test("链已经很长:重启后失败照样收得进,接在链尾;深度只记录、不设上限(ADR-0023 第 5 条)")
    func longChainStillReceivesFailure() async throws {
        let url = tempURL()
        do {
            let store = try EventStore(url: url)
            let root = try #require(try store.append(typed(), source: BuiltinRoutes.keyboardEntry, hops: 0, rootSeq: nil,
                                                     recordedAt: 1, targets: []))
            _ = try store.append(SourceEvent(id: "d", type: "task.desktop", subject: "deep", body: .object(["instruction": .string("x")])),
                                 source: "main", hops: 10_000, rootSeq: root.seq, recordedAt: 2, targets: ["board"])
        }
        let store = try EventStore(url: url)
        let board = TaskLedger(appSource: BuiltinRoutes.appSource)
        let outcome = await TaskBoardStartup.run(hub: EventHub(store: store, routes: BuiltinRoutes.table), board: board,
                                                 onProblem: { _ in })
        #expect(outcome.reissued == ["deep"])
        #expect(board.card(taskID: "deep")?.failureReason == .processRestart)
        let failed = try #require(try store.events(ofType: "task.failed").events.first)
        #expect(failed.rootSeq == 1 && failed.hops == 10_001)
    }
}
