import Foundation
import Testing
import TestTempRoot
import TestWaits
@testable import AgentCore
@testable import EventCore
@testable import Session
@testable import TaskBoard
@testable import Vela

/// 一次性的门(同 MCPServerTests 里那个):开之前 wait 的都挂着,开了之后都直接过
final class Latch: @unchecked Sendable {
    private let lock = NSLock()
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func open() {
        let waiting: [CheckedContinuation<Void, Never>] = lock.withLock {
            opened = true
            defer { waiters = [] }
            return waiters
        }
        waiting.forEach { $0.resume() }
    }

    /// 等门开(测试自己等):开着立即过;门一直不开时到上限(默认 5 秒)记一条失败(落在调用处),不再挂住
    func wait(sourceLocation: SourceLocation = #_sourceLocation) async {
        _ = await TestWaits.bounded(sourceLocation: sourceLocation) { await self.unboundedWait() }
    }

    /// 同 `wait`,但不理会取消、不记失败:替身在「会被测试主动取消的任务里」演卡住时停在这里,
    /// 解围只靠测试 `open()`——走有界版的话,取消会被当成一条失败记在测试头上,门也会跟着取消自己打开
    func waitIgnoringCancellation() async {
        await unboundedWait()
    }

    private func unboundedWait() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let go = lock.withLock { () -> Bool in
                if opened { return true }
                waiters.append(continuation)
                return false
            }
            if go { continuation.resume() }
        }
    }
}

/// 取到就不放手的节点
private struct StuckNode: EventNode {
    let id: String
    let release: Latch

    func handle(_ event: SubscriberEvent, emit: EmitHandle) async throws {
        await release.waitIgnoringCancellation()
    }
}

/// 运行中重新加载干活 Agent(/reload,ADR-0031):换 profile、节点与路由,在跑的任务不受影响
@MainActor
@Suite("重新加载:干活 Agent", .timeLimit(.minutes(5)))
struct WorkerReloadTests {
    typealias Model = WorkerAgentPoolTests.Model

    @MainActor
    struct Rig {
        let hub: EventHub
        let board: TaskLedger
        let agents: AgentAssembly
        let approvals: TaskCardApprover
        let signal: ChangeSignal

        func until(_ condition: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async throws {
            try await signal.until(condition, sourceLocation: sourceLocation)
        }

        func runner(_ profile: AgentProfile, _ model: Model) -> WorkerAgentRunner {
            WorkerAgentRunner(profile: profile, occupancy: ScreenOccupancy(), model: model, tools: WorkerAgentPoolTests.Tools(),
                              sensors: WorkerAgentPoolTests.Screen(), approvals: approvals, permissions: PermissionState(),
                              frontmostBundleID: { nil }, landing: { $0 })
        }

        /// 换成这几份 profile;路由表照组装根的口径按全部类型重建默认表并装进 hub
        func reload(_ profiles: [AgentProfile], _ model: Model) async -> AgentAssembly.WorkerSwap {
            await agents.replaceWorkers(profiles.map { runner($0, model) }) { kinds in
                let table = BuiltinRoutes.defaultTable(workers: kinds)
                await hub.install(table)
                return table
            }
        }

        func dispatch(_ taskID: String, kind: String) async {
            await hub.receive(SourceEvent(id: "d-\(taskID)", type: "task.\(kind)", subject: taskID,
                                          body: .object(["instruction": .string("做 \(taskID)")])), from: "main")
        }

        func column(_ taskID: String) -> TaskColumn? { board.card(taskID: taskID)?.column }
    }

    fileprivate func makeRig(worker: Model, routes: RouteTable = BuiltinRoutes.table,
                             store: EventStore = EventStore.inMemory()) async -> Rig {
        let hub = EventHub(store: store, routes: routes)
        let board = TaskLedger(appSource: BuiltinRoutes.appSource)
        let signal = ChangeSignal()
        signal.watch(board)
        worker.notify(signal)
        let startup = Task { await TaskBoardStartup.run(hub: hub, board: board, onProblem: { _ in }) }
        let feed = ChatFeed()
        let approvals = TaskCardApprover()
        let tools = AgentAssembly.mainTools(routes: BuiltinRoutes.table, board: board)
        let main = MainAgentRunner(model: Model([WorkerAgentPoolTests.say("好")]), tools: tools, status: AgentAssemblyTests.Panel(), feed: feed,
                                   context: InFlightTasksContext(board: board))
        let placeholder = Rig(hub: hub, board: board, agents: AgentAssembly(.init(
            hub: hub, board: board, feed: feed, main: main, tools: tools, workers: [], approvals: approvals, sessions: AgentSessions(),
            releasePointing: { _ in })), approvals: approvals, signal: signal)
        placeholder.agents.workers = AgentProfile.builtinWorkers.map { placeholder.runner($0, worker) }
        await placeholder.agents.start(after: startup)
        return placeholder
    }

    private static let research = AgentProfile(id: "research", summary: "查资料", systemPrompt: "你来查资料。",
                                               observesScreen: false, usesScreen: false)

    @Test("改了 profile:在跑的任务用开工时那份跑完,之后的新任务用新的")
    func runningKeepsOldProfile() async throws {
        let model = Model([WorkerAgentPoolTests.say("t1 好了"), WorkerAgentPoolTests.say("t2 好了")], holding: [1])
        let rig = await makeRig(worker: model)
        await rig.dispatch("t1", kind: "desktop")
        try await rig.until { model.requests.count == 1 }

        var desktop = AgentProfile.desktop
        desktop = AgentProfile(id: desktop.id, summary: desktop.summary, systemPrompt: "新的桌面提示词",
                               toolNames: desktop.toolNames, observesScreen: desktop.observesScreen, usesScreen: desktop.usesScreen,
                               maxConcurrent: desktop.maxConcurrent)
        let swap = await rig.reload([desktop, AgentProfile.rewrite], model)
        #expect(swap == .init(kinds: ["desktop", "rewrite"], added: [], removed: ["claude-code", "opencode"], kept: []))

        model.release(1)
        try await rig.until { rig.column("t1") == .completed }
        await rig.dispatch("t2", kind: "desktop")
        try await rig.until { rig.column("t2") == .completed }
        // 只比第一行:这套工具里没有看图的,提示词里提到它们的两处会拿掉
        let firstLine = try #require(AgentProfile.desktop.systemPrompt.split(separator: "\n").first)
        #expect(model.requests[0].system.hasPrefix(firstLine))
        #expect(model.requests[1].system.hasPrefix("新的桌面提示词"))
    }

    @Test("新加的类型:接上节点、路由表有它、主 Agent 能派;派过去的任务做完")
    func addsKind() async throws {
        let model = Model([WorkerAgentPoolTests.say("查到了")])
        let rig = await makeRig(worker: model)
        #expect(rig.agents.tools.kindIDs == BuiltinRoutes.workerKinds)

        let swap = await rig.reload(AgentProfile.builtinWorkers + [Self.research], model)
        #expect(swap.added == ["research"])
        #expect(await rig.hub.connectedNodes.contains("research"))
        #expect(rig.agents.tools.kindIDs == (BuiltinRoutes.workerKinds + ["research"]).sorted())
        #expect(rig.agents.tools.specs.contains { $0.description.contains("research:查资料") })

        await rig.dispatch("t1", kind: "research")
        try await rig.until { rig.column("t1") == .completed }
        #expect(rig.board.card(taskID: "t1")?.conclusion == "查到了")
    }

    @Test("去掉的类型:还有任务在跑就先留着、结果照常交回;空闲了再重新加载才断开节点、不再能派")
    func removesKindWhenIdle() async throws {
        let model = Model([WorkerAgentPoolTests.say("改好了")], holding: [1])
        let rig = await makeRig(worker: model)
        await rig.dispatch("t1", kind: "rewrite")
        try await rig.until { model.requests.count == 1 }

        let busy = await rig.reload([AgentProfile.desktop], model)
        #expect(busy == .init(kinds: ["desktop", "rewrite"], added: [], removed: ["claude-code", "opencode"], kept: ["rewrite"]))
        // 留着的只接着收它的结果、捎话与停止:节点还接着,主 Agent 不再往那里派
        #expect(await rig.hub.connectedNodes.contains("rewrite"))
        #expect(rig.agents.tools.kindIDs == ["desktop"])
        model.release(1)
        try await rig.until { rig.column("t1") == .completed }

        let idle = await rig.reload([AgentProfile.desktop], model)
        #expect(idle == .init(kinds: ["desktop"], added: [], removed: ["rewrite"], kept: []))
        #expect(await !rig.hub.connectedNodes.contains("rewrite"))
        #expect(rig.agents.tools.kindIDs == ["desktop"])
    }
}

extension WorkerReloadTests {
    /// 两万条要写好几秒:放在后台写,压在主线程上的话,同时在跑的别的测试都等超时
    private nonisolated static func fillOldDeliveries(_ store: EventStore) throws {
        for index in 0..<20_000 {
            let event = SourceEvent(id: "old-\(index)", type: "task.rewrite", subject: "o\(index)", body: .object([:]))
            let sent = try #require(try store.append(event, source: "main", hops: 0, rootSeq: nil, recordedAt: 0, targets: ["rewrite"]))
            try store.markTaken(node: "rewrite", seq: sent.seq)
        }
    }

    @Test("节点卡着、旧投递又多:等到 2 秒就断开")
    func stuckNodeDisconnectsOnTime() async throws {
        let model = Model([WorkerAgentPoolTests.say("好")])
        let store = EventStore.inMemory()
        try await Task.detached { try Self.fillOldDeliveries(store) }.value
        let rig = await makeRig(worker: model, store: store)
        let release = Latch()
        await rig.hub.connect(StuckNode(id: "rewrite", release: release))
        let clock = ContinuousClock()
        var installed = clock.now
        _ = await rig.agents.replaceWorkers([rig.runner(.desktop, model)]) { kinds in
            await rig.dispatch("t1", kind: "rewrite")
            let table = BuiltinRoutes.defaultTable(workers: kinds)
            await rig.hub.install(table)
            installed = clock.now
            return table
        }
        let waited = clock.now - installed
        release.open()
        #expect(waited >= .seconds(2), "\(waited)")
        // 走到这里就是到点断开的:节点要等下面放行才肯走。晚了多少是快慢,只在 VELA_PERF_TESTS=1 时查
        if ProcessInfo.processInfo.environment["VELA_PERF_TESTS"] == "1" { #expect(waited < .seconds(4), "\(waited)") }
        #expect(await !rig.hub.connectedNodes.contains("rewrite"))
    }

    @Test("重新加载正好去掉派过去的那种:不管节点取没取到,卡都不停在「已派」")
    func dispatchDuringRemoval() async throws {
        for _ in 0..<40 {
            let model = Model([WorkerAgentPoolTests.say("好")])
            let rig = await makeRig(worker: model)
            _ = await rig.agents.replaceWorkers([rig.runner(.desktop, model)]) { kinds in
                await rig.dispatch("t1", kind: "rewrite")
                let table = BuiltinRoutes.defaultTable(workers: kinds)
                await rig.hub.install(table)
                return table
            }
            try #require(await TestWaits.untilOnMain { rig.column("t1")?.isFinished == true })
        }
    }

    @Test("去掉的类型还有投给它、没人取走的任务事件(派出后池子与看板都还没收到):先留着")
    func keepsKindWithPendingDelivery() async throws {
        let model = Model([WorkerAgentPoolTests.say("好")])
        let rig = await makeRig(worker: model)
        await rig.hub.disconnect("rewrite")
        await rig.hub.disconnect(TaskBoardNode.nodeID)
        await rig.dispatch("t1", kind: "rewrite")
        let swap = await rig.reload([AgentProfile.desktop], model)
        #expect(swap.kept == ["rewrite"])
        #expect(!swap.removed.contains("rewrite"))
    }

    @Test("真实链路:TriggerSources 换默认表与规则并装进 hub,新加的 agent 主 Agent 能派、派过去做完")
    func liveRouteChain() async throws {
        let dir = TestTempRoot.url.appendingPathComponent("vela-reload-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let routes = RouteTableLoader(defaultTable: BuiltinRoutes.table, userTableURL: dir.appendingPathComponent("routes.json"),
                                      rules: BuiltinRoutes.taskRules.all)
        let reloader = TriggerRouteReloader.make(routes: routes, triggersURL: dir.appendingPathComponent("triggers.json"))
        reloader.reloadRoutes()
        let model = Model([WorkerAgentPoolTests.say("查到了")])
        let rig = await makeRig(worker: model, routes: routes.current)
        let sources = TriggerSources(reloader: reloader, hub: rig.hub,
                                     notices: .init(routeLoad: { _ in }, problem: { _ in }, message: { _ in }), stateURL: nil)

        let runners = (AgentProfile.builtinWorkers + [Self.research]).map { rig.runner($0, model) }
        let swap = await rig.agents.replaceWorkers(runners) { kinds in
            let outcome = await sources.reloadWorkers(kinds)
            #expect(outcome.routes?.origin == .builtin)
            return routes.current
        }
        #expect(swap.added == ["research"])
        #expect(await rig.hub.routes == BuiltinRoutes.defaultTable(workers: BuiltinRoutes.workerKinds + ["research"]))
        #expect(await rig.hub.routes.declares(node: "main", produces: "task.research") == true)
        #expect(rig.agents.tools.kindIDs == (BuiltinRoutes.workerKinds + ["research"]).sorted())
        await rig.dispatch("t1", kind: "research")
        try await rig.until { rig.column("t1") == .completed }
        await sources.stop()
    }
}

/// /reload 的入口:读 agents 与 skills 目录、摘要怎么写
@MainActor
@Suite("重新加载:入口与摘要", .timeLimit(.minutes(5)))
struct ConfigReloaderTests {
    private func tempDirectory() throws -> URL {
        let dir = TestTempRoot.url.appendingPathComponent("vela-reload-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("坏的 agent 文件不采用、问题报出来;好的照用;skill 计数;MCP 照报;main.json 换了主 Agent 的配置就说明一句")
    func reloadsDirectories() async throws {
        let agents = try tempDirectory()
        let skills = try tempDirectory()
        try Data(#"{"summary": "记笔记", "systemPrompt": "你来记。", "usesScreen": false}"#.utf8)
            .write(to: agents.appendingPathComponent("notes.json"))
        try Data(#"{"summary": "缺提示词"}"#.utf8).write(to: agents.appendingPathComponent("research.json"))
        try Data(#"{"mcp": ["pulse"]}"#.utf8).write(to: agents.appendingPathComponent("main.json"))
        try Data("---\nname: tidy\ndescription: 收拾\n---\n照做。\n".utf8).write(to: skills.appendingPathComponent("tidy.md"))

        var received: [String] = []
        var mainReceived: AgentProfile?
        let approvals = TaskCardApprover()
        let reloader = ConfigReloader(.init(
            agentsDirectory: agents, skillsDirectory: skills,
            reloadMCP: { .init(configured: 2, disconnected: 1, problems: []) },
            reloadHooks: { .init(rules: 0, problems: []) },
            makeWorker: { profile in
                WorkerAgentRunner(profile: profile, occupancy: ScreenOccupancy(), model: WorkerAgentPoolTests.Model([]), tools: WorkerAgentPoolTests.Tools(),
                                  sensors: nil, approvals: approvals, permissions: PermissionState(),
                                  frontmostBundleID: { nil }, landing: { $0 })
            },
            replaceWorkers: { runners in
                received = runners.map(\.profile.id)
                return (.init(kinds: received, added: ["notes"], removed: [], kept: []), nil)
            },
            replaceMain: { profile in
                mainReceived = profile
                return profile != AgentProfile.main
            }))
        let text = await reloader.reload()
        #expect(received == ["claude-code", "desktop", "notes", "opencode", "rewrite"])
        #expect(mainReceived == AgentProfile(id: "main", summary: AgentProfile.main.summary, systemPrompt: AgentProfile.main.systemPrompt,
                                             observesScreen: .onDemand, usesScreen: false, mcpServers: ["pulse"]))
        #expect(text == "已重新加载:MCP 2 个 server,已断开 1 个,用到时按新配置重连;钩子规则 0 条;skill 1 个;"
            + "Agent 配置 5 份(主 Agent 的配置已换,下一轮生效;新增 notes;1 处问题,相应文件没采用:research.json:新 agent 要有 systemPrompt(整份系统提示词))")
    }

    @Test("换类型清单:没有 routes.json 时默认表换成新的;routes.json 引用了新 agent 的,之前不认、换完就采用(produces 照 hub 同一判定)")
    func routesFollowWorkerKinds() throws {
        let dir = try tempDirectory()
        let url = dir.appendingPathComponent("routes.json")
        let routes = RouteTableLoader(defaultTable: BuiltinRoutes.table, userTableURL: url, rules: BuiltinRoutes.taskRules.all)
        let reloader = TriggerRouteReloader(routes: routes, triggers: TriggerConfigLoader(url: dir.appendingPathComponent("triggers.json")))
        let kinds = AgentProfile.builtinWorkers.map(\.id) + ["research"]
        // 用户表引用 research:只认内建时不采用,换上含 research 的清单才采用
        try JSONEncoder().encode(BuiltinRoutes.defaultTable(workers: kinds)).write(to: url)
        #expect(reloader.reloadRoutes().routes?.origin == .previous)
        #expect(routes.current.nodes["research"] == nil)
        let adopted = reloader.replaceWorkers(kinds)
        #expect(adopted.routes?.origin == .user)
        #expect(reloader.workerKinds == kinds)
        #expect(routes.current.declares(node: "research", produces: "task.completed") == true)
        #expect(routes.current.declares(node: "main", produces: "task.research") == true)

        // 没有用户表:默认表换成按新清单建的那份
        try FileManager.default.removeItem(at: url)
        let builtin = reloader.replaceWorkers(kinds)
        #expect(builtin.routes?.origin == .builtin)
        #expect(routes.current == BuiltinRoutes.defaultTable(workers: kinds))
    }

    @Test("agents 目录改了自动重新加载:新建、原地改都认,摘要交出来;内容与用着的一样就不动")
    func reloadsWhenAgentsChange() async throws {
        let agents = try tempDirectory()
        let approvals = TaskCardApprover()
        var servers: [[String]] = []
        var summaries: [String] = []
        let reloader = ConfigReloader(.init(
            agentsDirectory: agents, skillsDirectory: try tempDirectory(),
            reloadMCP: { .init(configured: 1, disconnected: 0, problems: []) },
            reloadHooks: { .init(rules: 0, problems: []) },
            makeWorker: { profile in
                WorkerAgentRunner(profile: profile, occupancy: ScreenOccupancy(), model: WorkerAgentPoolTests.Model([]), tools: WorkerAgentPoolTests.Tools(),
                                  sensors: nil, approvals: approvals, permissions: PermissionState(),
                                  frontmostBundleID: { nil }, landing: { $0 })
            },
            replaceWorkers: { runners in
                servers.append(runners.first { $0.profile.id == "desktop" }?.profile.mcpServers ?? [])
                return (.init(kinds: runners.map(\.profile.id), added: [], removed: [], kept: []), nil)
            },
            replaceMain: { _ in false }))
        reloader.startWatching(from: AgentProfileStore.load(from: agents), debounce: .milliseconds(100)) { summaries.append($0) }
        defer { reloader.stopWatching() }
        let file = agents.appendingPathComponent("desktop.json")
        try Data(#"{"mcp": ["pulse"]}"#.utf8).write(to: file)
        #expect(await TestWaits.untilOnMain { !summaries.isEmpty })
        // 原地改写:不换 inode,目录没有动静
        let handle = try FileHandle(forWritingTo: file)
        try handle.truncate(atOffset: 0)
        try handle.write(contentsOf: Data(#"{"mcp": ["pulse", "curator"]}"#.utf8))
        try handle.close()
        #expect(await TestWaits.untilOnMain { servers.last == ["pulse", "curator"] && summaries.count == servers.count })
        let count = servers.count
        // 设置页保存自己重新加载过一次:目录再有动静,内容一样就不再来一遍
        try Data(#"{"mcp": ["pulse", "curator"]}"#.utf8).write(to: file, options: .atomic)
        try await Task.sleep(for: .milliseconds(800))
        #expect(servers.count == count)
        #expect(summaries.allSatisfy { $0.hasPrefix("已重新加载:") })
    }

    @Test("两次重新加载排成一串:后一次等前一次换完干活 Agent 才开始")
    func reloadsInSeries() async throws {
        let agents = try tempDirectory()
        let skills = try tempDirectory()
        let gate = Latch()
        let entered = Latch()
        var log: [String] = []
        var calls = 0
        let approvals = TaskCardApprover()
        let reloader = ConfigReloader(.init(
            agentsDirectory: agents, skillsDirectory: skills,
            reloadMCP: { .init(configured: 0, disconnected: 0, problems: []) },
            reloadHooks: { .init(rules: 0, problems: []) },
            makeWorker: { profile in
                WorkerAgentRunner(profile: profile, occupancy: ScreenOccupancy(), model: WorkerAgentPoolTests.Model([]), tools: WorkerAgentPoolTests.Tools(),
                                  sensors: nil, approvals: approvals, permissions: PermissionState(),
                                  frontmostBundleID: { nil }, landing: { $0 })
            },
            replaceWorkers: { runners in
                calls += 1
                let n = calls
                log.append("开始 \(n)")
                if n == 1 {
                    entered.open()
                    await gate.waitIgnoringCancellation() // 替身停在门上(被测那一方的任务),不是测试在等
                }
                log.append("换完 \(n)")
                return (.init(kinds: runners.map(\.profile.id), added: [], removed: [], kept: []), nil)
            },
            replaceMain: { _ in false }))
        let first = Task { await reloader.reload() }
        await entered.wait()
        let second = Task { await reloader.reload() }
        gate.open()
        _ = await TestWaits.finished(first)
        _ = await TestWaits.finished(second)
        #expect(log == ["开始 1", "换完 1", "开始 2", "换完 2"])
    }

    @Test("摘要:各处的问题只带第一条,其余说见日志;留着的、路由表没采用的都写明")
    func summaryWithProblems() {
        var skills = SkillLibrary.Loaded()
        skills.problems = ["a.md:没有 front-matter", "b.md:名字不对"]
        let text = ConfigReloader.summary(
            mcp: .init(configured: 1, disconnected: 0, problems: ["mcp.json:servers 要是数组", "mcp.json:第二处"]),
            hooks: .init(rules: 3, problems: ["hooks.json:hooks 里有认不得的事件「PreToolUse」(能挂:…)", "第二处"]),
            skills: skills, agentProblems: [],
            swap: .init(kinds: ["desktop", "rewrite"], added: [], removed: [], kept: ["rewrite"]),
            routeProblem: "routes.json 没采用,沿用上一份:节点 x app 不认得", mainChanged: false)
        #expect(text == "已重新加载:MCP 1 个 server(mcp.json 没采用,沿用上一份:mcp.json:servers 要是数组,另有 1 处见日志);"
            + "钩子规则 3 条(hooks.json 没采用,沿用上一份:hooks.json:hooks 里有认不得的事件「PreToolUse」(能挂:…),另有 1 处见日志);"
            + "skill 0 个(2 处问题:a.md:没有 front-matter);"
            + "Agent 配置 2 份(rewrite 已从配置里去掉,但还有任务在跑,先留着,跑完后再重新加载才去掉;"
            + "routes.json 没采用,沿用上一份:节点 x app 不认得)")
    }
}
