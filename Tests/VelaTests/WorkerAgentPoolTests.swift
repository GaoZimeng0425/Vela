import Foundation
import MCPServer
import Testing
import TestTempRoot
@testable import AgentCore
@testable import EventCore
@testable import Session
@testable import TaskBoard
@testable import Vela

/// 干活 Agent 接进 EventHub(ADR-0024 4.2;第 6 节第 6 步验收里干活 Agent 那几条)。
/// 用真日志库(内存)+ 看板 + 假模型;主 Agent 还没接,用测试直接以 main 的身份发任务事件。
@MainActor
@Suite("WorkerAgentPool", .timeLimit(.minutes(1)))
struct WorkerAgentPoolTests {
    /// 假模型:按剧本逐次回复;指定的第几次请求挂住,等 release 放开(挂住靠 continuation,不轮询)。
    /// 每收到一次请求就给接上的信号发一次(`notify`),测试据此等「问到第几次了」
    final class Model: LanguageModel, @unchecked Sendable {
        private let lock = NSLock()
        private let replies: [AssistantMessage]
        private let holds: Set<Int>
        private var released: Set<Int> = []
        private var holding: [Int: CheckedContinuation<Void, Never>] = [:]
        private var seen: [ModelRequest] = []
        private var signals: [ChangeSignal] = []
        init(_ replies: [AssistantMessage], holding holds: Set<Int> = []) {
            self.replies = replies
            self.holds = holds
        }

        var requests: [ModelRequest] { lock.withLock { seen } }
        /// 每收到一次请求、每放开一次都发信号
        func notify(_ signal: ChangeSignal) { lock.withLock { signals.append(signal) } }
        func release(_ call: Int) {
            let waiting = lock.withLock { () -> CheckedContinuation<Void, Never>? in
                released.insert(call)
                return holding.removeValue(forKey: call)
            }
            waiting?.resume()
        }

        func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, Error> {
            let (n, reply, listeners) = lock.withLock { () -> (Int, AssistantMessage, [ChangeSignal]) in
                seen.append(request)
                return (seen.count, replies[min(seen.count, replies.count) - 1], signals)
            }
            listeners.forEach { $0.fire() }
            return AsyncThrowingStream { continuation in
                let task = Task {
                    do {
                        if holds.contains(n) { await self.hold(n) }
                        try Task.checkCancellation()
                        continuation.yield(.done(reply))
                        continuation.finish()
                    } catch {
                        continuation.finish(throwing: error)
                    }
                }
                continuation.onTermination = { _ in task.cancel() }
            }
        }

        /// 挂住第 n 次请求,直到 release(n) 或被取消
        private func hold(_ n: Int) async {
            await withTaskCancellationHandler {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    let go = lock.withLock { () -> Bool in
                        if released.contains(n) || Task.isCancelled { return true }
                        holding[n] = continuation
                        return false
                    }
                    if go { continuation.resume() }
                }
            } onCancel: {
                lock.withLock { holding.removeValue(forKey: n) }?.resume()
            }
        }

        /// 第 n 次请求里最后一条 user 条目
        func lastUser(_ n: Int) -> String? {
            requests[n - 1].items.compactMap { item -> String? in if case .user(let t) = item { t } else { nil } }.last
        }
    }

    struct Tools: ToolExecuting {
        let specs = ["click", "type_text", "run_script"].map { ToolSpec(name: $0, description: $0, parameters: []) }
        func execute(_ call: ToolCall) async throws -> ToolResult { .success("\(call.name) 完成") }
    }

    struct Screen: Sensing {
        func observe() async -> Observation {
            TaskTarget.current?.note(pid: 1, name: "测试应用") // 与真传感器一样:观察过就认下目标
            return Observation(text: "屏幕")
        }
    }

    static let click = AssistantMessage(text: "", calls: [ToolCall(id: "c", name: "click", args: [:])])
    static func say(_ text: String) -> AssistantMessage { AssistantMessage(text: text, calls: []) }

    /// 一套接好的环境
    struct Rig {
        let store: EventStore
        let hub: EventHub
        let board: TaskLedger
        let pool: WorkerAgentPool
        let approvals: TaskCardApprover
        /// 看板、放行、模型请求、干活 Agent 节点收下投递,一变就发
        let signal: ChangeSignal
        /// 各干活 Agent 节点(包了一层,记下收下了几条、抛过什么错)
        let nodes: [String: SignallingNode]

        /// 等到条件成立(见 `ChangeSignal`)
        @MainActor func until(_ condition: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async throws {
            try await signal.until(condition, sourceLocation: sourceLocation)
        }
    }

    /// 直通的测试(WorkerPassThroughTests)也用它;store 不给就用内存库
    func makeRig(_ model: Model, routes: RouteTable = BuiltinRoutes.table, store given: EventStore? = nil,
                 approvalTimeout: Duration = .seconds(60), boundary: Int? = nil,
                 profiles: [AgentProfile]? = nil, mcp: MCPMounting? = nil,
                 screen: ScreenOccupancy = ScreenOccupancy(),
                 tools: any ToolExecuting = Tools(), sessions: AgentSessions = AgentSessions(),
                 before: (EventHub) async -> Void = { _ in },
                 afterRunReturned: (@MainActor (String) async -> Void)? = nil,
                 gate: (@MainActor (WorkerAgentRunner.GatePoint, String) async -> Void)? = nil,
                 wrap: (any LanguageModel) -> any LanguageModel = { $0 },
                 permissions: PermissionState? = nil) async -> Rig {
        let store = given ?? EventStore.inMemory()
        let hub = EventHub(store: store, routes: routes)
        let board = TaskLedger(appSource: BuiltinRoutes.appSource)
        let signal = ChangeSignal()
        signal.watch(board)
        model.notify(signal)
        await TaskBoardStartup.run(hub: hub, board: board, onProblem: { _ in })
        await before(hub)
        let approvals = TaskCardApprover(timeout: approvalTimeout)
        signal.watch(approvals.$pending)
        let runners = (profiles ?? AgentProfile.builtinWorkers).map { profile in
            WorkerAgentRunner(profile: profile, occupancy: screen, model: wrap(model), tools: tools,
                              sensors: Screen(), approvals: approvals, permissions: permissions ?? PermissionState(),
                              frontmostBundleID: { nil }, landing: { $0 }, sessions: sessions)
        }
        for runner in runners { runner.testGate = gate }
        let pool = WorkerAgentPool(runners: runners, startupBoundary: boundary ?? 0, eventsUnderRoot: { root in
            (try? store.events(rootSeq: root).events) ?? []
        }, screen: screen, mcp: mcp, history: { board.card(taskID: $0).flatMap(WorkerAgentPool.Ended.init) },
        recordedChildren: { board.spawnedByParent() },
        afterRunReturned: afterRunReturned)
        pool.reissueFailure = AgentAssembly.appFailureReissue(hub: hub)
        var nodes: [String: SignallingNode] = [:]
        for kind in BuiltinRoutes.workerKinds {
            let node = SignallingNode(WorkerAgentNode(id: kind, pool: pool), signal: signal)
            nodes[kind] = node
            await hub.connect(node)
        }
        return Rig(store: store, hub: hub, board: board, pool: pool, approvals: approvals, signal: signal, nodes: nodes)
    }

    private func dispatch(_ hub: EventHub, _ taskID: String, kind: String = "desktop", _ instruction: String = "打开备忘录") async {
        await hub.receive(SourceEvent(id: "d-\(taskID)", type: "task.\(kind)", subject: taskID,
                                      body: .object(["instruction": .string(instruction)])), from: "main")
    }

    private func send(_ hub: EventHub, _ type: String, _ taskID: String, text: String? = nil) async {
        let body: JSON = .object(text.map { ["text": .string($0)] } ?? [:])
        await hub.receive(SourceEvent(id: "\(type)-\(taskID)-\(UUID().uuidString)", type: type, subject: taskID, body: body),
                          from: "main")
    }

    private func column(_ rig: Rig, _ taskID: String) -> TaskColumn? { rig.board.card(taskID: taskID)?.column }

    /// 一次请求里读进的 user 条目
    private func userTexts(_ request: ModelRequest) -> [String] {
        request.items.compactMap { item -> String? in if case .user(let t) = item { t } else { nil } }
    }

    /// 每张卡的经手记录与事件日志逐条对得上:序号指向的那条事件,来源与收到时刻就是经手人与时刻
    private func handlingsMatchLog(_ rig: Rig) throws {
        let events = try rig.store.events(in: 0...Int.max).events
        let bySeq = Dictionary(uniqueKeysWithValues: events.map { ($0.seq, $0) })
        for card in rig.board.allCards {
            for handling in card.handlings {
                let event = try #require(bySeq[handling.seq])
                #expect(event.source == handling.actor)
                #expect(event.recordedAt == handling.at)
                #expect(event.subject == card.taskID)
            }
        }
    }

    @Test("派两件、停一件:排队的那件被停,不起运行、卡进「已停止」;另一件做完;经手与事件日志对得上")
    func dispatchTwoStopOne() async throws {
        let model = Model([Self.click, Self.say("建好了")], holding: [1])
        let rig = await makeRig(model)
        await dispatch(rig.hub, "t1")
        await dispatch(rig.hub, "t2")
        try await rig.until { model.requests.count == 1 && rig.pool.waitingTaskIDs == ["t2"] }
        await send(rig.hub, "task.desktop.stop", "t2")
        try await rig.until { column(rig, "t2") == .stopped }
        model.release(1)
        try await rig.until { column(rig, "t1") == .completed }
        await rig.pool.drainEmits()
        #expect(model.requests.count == 2) // t2 从没问过模型
        #expect(rig.board.card(taskID: "t1")?.conclusion == "建好了")
        #expect(rig.board.card(taskID: "t1")?.steps.map(\.tool) == ["click"])
        #expect(rig.board.card(taskID: "t2")?.failureReason == .stopped)
        #expect(rig.board.card(taskID: "t2")?.handlings.map(\.action) == [.moved(to: .dispatched), .stop, .moved(to: .stopped)])
        try handlingsMatchLog(rig)
        // 干活 Agent 的事件经产出句柄交回:深度 +1、根序号是派活那条
        let progress = try rig.store.events(ofType: "task.progress").events.filter { $0.subject == "t1" }
        let dispatched = try #require(try rig.store.events(ofType: "task.desktop").events.first { $0.subject == "t1" })
        #expect(progress.allSatisfy { $0.hops == dispatched.hops + 1 && $0.rootSeq == dispatched.rootSeq && $0.source == "desktop" })
    }

    @Test("对正在跑的任务捎话:下一步就带上,已走的步骤不作废,结果里读到 1 条")
    func noticeRunning() async throws {
        let model = Model([Self.click, Self.say("按新话做完了")], holding: [1])
        let rig = await makeRig(model)
        await dispatch(rig.hub, "t1")
        try await rig.until { model.requests.count == 1 }
        await send(rig.hub, "task.desktop.notice", "t1", text: "换成红色")
        try await rig.until { rig.board.card(taskID: "t1")?.handlings.contains { $0.action == .notice } == true }
        model.release(1)
        try await rig.until { column(rig, "t1") == .completed }
        #expect(model.lastUser(2) == "〔主 Agent 捎话〕\n换成红色")
        #expect(rig.board.card(taskID: "t1")?.steps.count == 1)
        #expect(rig.board.card(taskID: "t1")?.noticesRead == 1)
        #expect(rig.board.card(taskID: "t1")?.noticesUnread == 0)
    }

    // MARK: - MCP 出了问题让该知道的知道(2026-12-21,ADR-0018)

    private func mcpMounting() -> MCPMounting {
        let url = TestTempRoot.url
            .appendingPathComponent("vela-pool-mcp-\(UUID().uuidString)").appendingPathComponent("mcp.json")
        return MCPMounting(configURL: url) { _ in }
    }

    @Test("MCP 出了问题:挂了这个 server、正在跑的任务,下一步读到一句事实;结果里带上这段时间的问题")
    func mcpProblemSteersRunningAndMarksResult() async throws {
        let mounting = mcpMounting()
        let model = Model([Self.click, Self.say("建好了")], holding: [1])
        let rig = await makeRig(model, profiles: [AgentProfile(id: "desktop", summary: "测试", systemPrompt: "你是测试",
                                                               mcpServers: ["lab"])], mcp: mounting)
        await dispatch(rig.hub, "t1")
        try await rig.until { model.requests.count == 1 }
        let problem = MCPProblem(server: "lab", kind: .failedToStart, message: "没启动好(找不到命令「x」),2秒后再试")
        mounting.record(problem)
        rig.pool.noteMCPProblem(problem)
        model.release(1)
        try await rig.until { column(rig, "t1") == .completed }
        let fact = "MCP server「lab」没启动好(找不到命令「x」),2秒后再试,挂载它的工具这次没挂上。"
        #expect(model.lastUser(2) == "〔系统 · MCP server「lab」〕\n\(fact)")
        #expect(rig.board.card(taskID: "t1")?.conclusion == "建好了\n\(fact)")
    }

    @Test("同一件任务对同一 server 同类问题只插一条;换一种事、换一台 server 照插")
    func mcpProblemSteersOncePerRun() async throws {
        let mounting = mcpMounting()
        let model = Model([Self.click, Self.click, Self.say("做完了")], holding: [1, 2])
        let rig = await makeRig(model, profiles: [AgentProfile(id: "desktop", summary: "测试", systemPrompt: "你是测试",
                                                               mcpServers: ["lab", "other"])], mcp: mounting)
        await dispatch(rig.hub, "t1")
        try await rig.until { model.requests.count == 1 }
        // 头一回照插;第二回同一 server 同类:一次运行里不再插
        rig.pool.noteMCPProblem(MCPProblem(server: "lab", kind: .failedToStart, message: "没启动好(头一回),2秒后再试"))
        rig.pool.noteMCPProblem(MCPProblem(server: "lab", kind: .failedToStart, message: "没启动好(第二回),4秒后再试"))
        model.release(1)
        try await rig.until { model.requests.count == 2 }
        #expect(model.lastUser(2)
            == "〔系统 · MCP server「lab」〕\nMCP server「lab」没启动好(头一回),2秒后再试,挂载它的工具这次没挂上。")
        // 换一种事(进程退出)、换一台 server:照插,下一步读到
        rig.pool.noteMCPProblem(MCPProblem(server: "lab", kind: .crashed, message: "进程退出了"))
        rig.pool.noteMCPProblem(MCPProblem(server: "other", kind: .failedToStart, message: "没启动好(x),2秒后再试"))
        model.release(2)
        try await rig.until { column(rig, "t1") == .completed }
        let third = userTexts(model.requests[2])
        #expect(third.filter { $0.contains("〔系统") }.count == 3, "头一回那条(在账上)+ 进程退出 + other;实际:\(third)")
        #expect(!third.contains { $0.contains("第二回") }) // 同类的第二回没有再插
        #expect(third.last
            == "〔系统 · MCP server「other」〕\nMCP server「other」没启动好(x),2秒后再试,挂载它的工具这次没挂上。")
    }

    @Test("没挂这个 server 的任务:不捎话,结果里也不带")
    func mcpProblemIgnoredWithoutMount() async throws {
        let mounting = mcpMounting()
        let model = Model([Self.click, Self.say("建好了")], holding: [1])
        let rig = await makeRig(model, mcp: mounting) // 内建的 profile 不挂 lab
        await dispatch(rig.hub, "t1")
        try await rig.until { model.requests.count == 1 }
        mounting.record(MCPProblem(server: "lab", kind: .crashed, message: "进程退出了"))
        rig.pool.noteMCPProblem(MCPProblem(server: "lab", kind: .crashed, message: "进程退出了"))
        model.release(1)
        try await rig.until { column(rig, "t1") == .completed }
        #expect(model.lastUser(2)?.contains("〔系统") != true) // 没捎话:下一步与以前一样,只有任务说明
        #expect(rig.board.card(taskID: "t1")?.conclusion == "建好了") // 结果里也没带事实
    }

    @Test("结果带 MCP 的事实:完成的接在结论后、失败的接在说明后,没说明就以事实为说明;已停止的不带;没有事实的原样")
    func resultFacts() {
        let fact = "MCP server「lab」进程退出了,它的工具现在用不了,要等它重新连上。"
        func result(_ outcome: WorkerTaskResult.Outcome) -> WorkerTaskResult {
            WorkerTaskResult(outcome: outcome, journalID: "j-1", noticesRead: 1, noticesUnread: 0)
        }
        #expect(WorkerAgentPool.withMCPFacts(result(.completed(conclusion: "建好了")), facts: [])
            == result(.completed(conclusion: "建好了")))
        #expect(WorkerAgentPool.withMCPFacts(result(.completed(conclusion: "建好了")), facts: [fact])
            == result(.completed(conclusion: "建好了\n\(fact)")))
        #expect(WorkerAgentPool.withMCPFacts(result(.failed(.error, detail: nil)), facts: [fact])
            == result(.failed(.error, detail: fact)))
        #expect(WorkerAgentPool.withMCPFacts(result(.failed(.stepsExhausted, detail: "做到一半")), facts: [fact])
            == result(.failed(.stepsExhausted, detail: "做到一半\n\(fact)")))
        #expect(WorkerAgentPool.withMCPFacts(result(.failed(.stopped, detail: "还没开工就被停止")), facts: [fact])
            == result(.failed(.stopped, detail: "还没开工就被停止")))
    }

    @Test("对排在队列里还没开工的任务捎话:它开工后第一件事就读到")
    func noticeQueued() async throws {
        let model = Model([Self.say("t1 好了"), Self.say("t2 好了")], holding: [1])
        let rig = await makeRig(model)
        await dispatch(rig.hub, "t1")
        await dispatch(rig.hub, "t2")
        try await rig.until { rig.pool.waitingTaskIDs == ["t2"] }
        await send(rig.hub, "task.desktop.notice", "t2", text: "只看今天的")
        try await rig.until { rig.board.card(taskID: "t2")?.handlings.contains { $0.action == .notice } == true }
        model.release(1)
        try await rig.until { column(rig, "t2") == .completed }
        #expect(model.lastUser(2) == "〔主 Agent 捎话〕\n只看今天的")
        #expect(rig.board.card(taskID: "t2")?.noticesRead == 1)
    }

    @Test("捎话或停止到的时候任务已经结束:回「没送到」,卡上添一笔经手")
    func undeliveredAfterFinish() async throws {
        let model = Model([Self.say("做完了")])
        let rig = await makeRig(model)
        await dispatch(rig.hub, "t1")
        try await rig.until { column(rig, "t1") == .completed }
        await send(rig.hub, "task.desktop.notice", "t1", text: "晚了")
        await send(rig.hub, "task.desktop.stop", "t1")
        try await rig.until {
            rig.board.card(taskID: "t1")?.handlings.filter { $0.action == .undelivered }.count == 2
        }
        let undelivered = try rig.store.events(ofType: "task.undelivered").events
        #expect(undelivered.map(\.source) == ["desktop", "desktop"])
        try handlingsMatchLog(rig)
    }

    @Test("停止正在跑的任务(事件)与任务卡上的停止按钮:都交「已停止」")
    func stopRunning() async throws {
        let model = Model([Self.click], holding: [1, 2])
        let rig = await makeRig(model)
        await dispatch(rig.hub, "t1")
        try await rig.until { model.requests.count == 1 }
        await send(rig.hub, "task.desktop.stop", "t1")
        try await rig.until { column(rig, "t1") == .stopped }
        await dispatch(rig.hub, "t2")
        try await rig.until { model.requests.count == 2 }
        rig.pool.stopFromCard(taskID: "t2")
        try await rig.until { column(rig, "t2") == .stopped }
        await rig.pool.drainEmits()
        // 停止生效了:没有多发「没送到」
        #expect(try rig.store.events(ofType: "task.undelivered").events.isEmpty)
        // 停止来源:卡上停的记 stoppedBy: user,事件停的不记(主 Agent 据此决定转不转述)
        let stoppedBy = try rig.store.events(ofType: "task.failed").events.map { event -> String? in
            guard case .object(let body) = event.body, case .string(let by)? = body["stoppedBy"] else { return nil }
            return "\(event.subject ?? ""):\(by)"
        }
        #expect(stoppedBy == [nil, "t2:user"])
    }

    @Test("任务卡上放行后,卡从「等放行」回到「进行中」;等过时限按拒绝收尾,卡进「失败」")
    func approvalOnCard() async throws {
        let script = AssistantMessage(text: "", calls: [ToolCall(id: "s", name: "run_script", args: ["command": "git push"])])
        let model = Model([script, Self.say("列好了")])
        let rig = await makeRig(model)
        await dispatch(rig.hub, "t1")
        // 等放行登记到放行中心(卡上的按钮也按它出),不等看板列:列由进度事件推,可能先于登记一拍
        try await rig.until { rig.approvals.pending.map(\.taskID) == ["t1"] && column(rig, "t1") == .awaitingApproval }
        answerApproval(rig.approvals, taskID: "t1", approved: true)
        try await rig.until { column(rig, "t1") == .completed }
        let moves = rig.board.card(taskID: "t1")?.handlings.compactMap { if case .moved(let c) = $0.action { c } else { nil } }
        #expect(moves == [.dispatched, .running, .awaitingApproval, .running, .completed])

        let slow = Model([script])
        let timing = await makeRig(slow, approvalTimeout: .milliseconds(30))
        await dispatch(timing.hub, "t9")
        try await timing.until { column(timing, "t9") == .failed }
        #expect(timing.board.card(taskID: "t9")?.failureReason == .approvalDenied)
        #expect(timing.board.card(taskID: "t9")?.failureDetail?.contains("无人处理") == true)
    }

    @Test("等放行时被停止:卡进「已停止」(不是放行被拒),也不多发「没送到」")
    func stopWhileAwaitingApproval() async throws {
        let script = AssistantMessage(text: "", calls: [ToolCall(id: "s", name: "run_script", args: ["command": "git push"])])
        let rig = await makeRig(Model([script, Self.say("不该到这")]))
        await dispatch(rig.hub, "t1")
        try await rig.until { rig.approvals.pending.map(\.taskID) == ["t1"] }
        await send(rig.hub, "task.desktop.stop", "t1")
        try await rig.until { column(rig, "t1") == .stopped }
        await rig.pool.drainEmits()
        #expect(rig.board.card(taskID: "t1")?.failureReason == .stopped)
        #expect(rig.approvals.pending.isEmpty)
        #expect(try rig.store.events(ofType: "task.undelivered").events.isEmpty)
    }

    @Test("收尾窗口(插队格已关、结果未发)到的捎话与停止:结果之后各回一条「没送到」")
    func lateInClosingWindow() async throws {
        let gate = TestGate()
        let rig = await makeRig(Model([Self.say("做完了")]), afterRunReturned: { _ in await gate.wait() })
        await dispatch(rig.hub, "t1")
        await gate.waitUntilWaiting()
        await send(rig.hub, "task.desktop.notice", "t1", text: "晚了")
        await send(rig.hub, "task.desktop.stop", "t1")
        // 两条都已被池子收下(投递取走),才开闸
        try await rig.until { rig.nodes["desktop"]?.handledTypes.count == 3 }
        await gate.open()
        try await rig.until {
            rig.board.card(taskID: "t1")?.handlings.filter { $0.action == .undelivered }.count == 2
        }
        await rig.pool.drainEmits()
        #expect(column(rig, "t1") == .completed)
        let events = try rig.store.events(in: 0...Int.max).events.filter { $0.subject == "t1" && $0.source == "desktop" }
        let completedAt = try #require(events.firstIndex { $0.type == "task.completed" })
        #expect(events[(completedAt + 1)...].map(\.type) == ["task.undelivered", "task.undelivered"])
    }

    @Test("同一任务号已在跑时再派:拒收,不起第二次运行")
    func duplicateDispatchRejected() async throws {
        let model = Model([Self.click, Self.say("好了")], holding: [1])
        let rig = await makeRig(model)
        await dispatch(rig.hub, "t1")
        try await rig.until { model.requests.count == 1 }
        await rig.hub.receive(SourceEvent(id: "d-t1-again", type: "task.desktop", subject: "t1",
                                          body: .object(["instruction": .string("再来")])), from: "main")
        try await rig.until { rig.nodes["desktop"]?.failures.count == 1 }
        #expect(rig.nodes["desktop"]?.failures.first?.contains("重复的派活") == true)
        model.release(1)
        try await rig.until { column(rig, "t1") == .completed }
        #expect(model.requests.count == 2)
    }

    @Test("套不上的派活(正文缺任务说明):交「出错」的失败,卡不停在「已派」")
    func unreadableDispatchFails() async throws {
        let model = Model([Self.say("不该跑")])
        let rig = await makeRig(model)
        await rig.hub.receive(SourceEvent(id: "d-bad", type: "task.desktop", subject: "bad", body: .object([:])), from: "main")
        try await rig.until { column(rig, "bad") == .failed }
        await rig.pool.drainEmits()
        #expect(rig.board.card(taskID: "bad")?.failureReason == .error)
        #expect(rig.board.card(taskID: "bad")?.failureDetail?.contains("任务说明读不出") == true)
        #expect(model.requests.isEmpty)
    }

    @Test("会动键鼠的活全机同一时刻只跑一件:改写排在电脑操作后面")
    func screenExclusive() async throws {
        let model = Model([Self.say("电脑操作好了"), Self.say("改好了")], holding: [1])
        let rig = await makeRig(model)
        await dispatch(rig.hub, "t1")
        await dispatch(rig.hub, "t2", kind: "rewrite", "把选中的改正式些")
        try await rig.until { model.requests.count == 1 && rig.pool.waitingTaskIDs == ["t2"] }
        model.release(1)
        try await rig.until { column(rig, "t2") == .completed }
        #expect(model.requests[1].tools.map(\.name) == ["type_text", "dispatch_task", "stop_task"])
    }

    @Test("上次进程留下的待取投递:不起运行,记「出错:进程重启时丢弃」")
    func discardedOnRestart() async throws {
        let model = Model([Self.say("不该跑")])
        let rig = await makeRig(model, boundary: 100) { hub in await self.dispatch(hub, "old") }
        await rig.pool.drainEmits()
        try await rig.until { rig.nodes["desktop"]?.failures.count == 1 }
        #expect(rig.nodes["desktop"]?.failures == ["进程重启时丢弃"])
        #expect(model.requests.isEmpty)
    }
}

/// 按任务号找到挂着的请求、按编号答(ADR-0036 第 3.5 节;这件任务没挂着就什么都不做)
@MainActor
private func answerApproval(_ approvals: TaskCardApprover, taskID: String, approved: Bool) {
    guard let card = approvals.pending.first(where: { $0.taskID == taskID }) else { return }
    approvals.answer(requestID: card.requestID, decision: approved ? .allowed : .denied, from: .mac)
}
