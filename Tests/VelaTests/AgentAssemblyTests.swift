import Foundation
import MCPServer
import StatusSurface
import Testing
import TestTempRoot
import TestWaits
import Transcriber
@testable import AgentCore
@testable import EventCore
@testable import Memory
@testable import Session
@testable import TaskBoard
@testable import Vela

/// 接线切换后的整体行为(ADR-0024 第 6 节第 6 步验收):语音入口拆两段、热键与听写不取消主 Agent、启动顺序与重启。
@MainActor
@Suite("AgentAssembly", .timeLimit(.minutes(5)))
struct AgentAssemblyTests {
    typealias Model = WorkerAgentPoolTests.Model

    final class Panel: StatusPresenting {
        var gateChoices: GateChoices?
        func show(_ phase: SessionPhase) {}
        func showHeard(_ text: String?) {}
    }

    /// 按住就开、松键出终稿的假转写器
    final class Transcriber: Transcribing, @unchecked Sendable {
        let text: String
        init(_ text: String) { self.text = text }
        func begin() async throws -> AsyncStream<PartialTranscript> { AsyncStream { $0.finish() } }
        func endAndFinalize() async throws -> FinalTranscript { FinalTranscript(text: text, degraded: false) }
    }

    /// 听写的替身:按住期间一直占着会话位
    final class HoldingDictation: SessionMode {
        var ran = false { didSet { onChange?() } }
        var onChange: (() -> Void)?
        func run(until release: ReleaseSignal) async {
            ran = true
            await release.wait()
        }
    }

    struct Rig {
        let hub: EventHub
        let board: TaskLedger
        let feed: ChatFeed
        let main: MainAgentRunner
        let agents: AgentAssembly
        let coordinator: SessionCoordinator
        let dictation: HoldingDictation
        /// 看板、消息列表、模型请求、听写替身一变就发
        let signal: ChangeSignal

        /// 等到条件成立(见 `ChangeSignal`)
        @MainActor func until(_ condition: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async throws {
            try await signal.until(condition, sourceLocation: sourceLocation)
        }
    }

    private func makeRig(store: EventStore, sessions: AgentSessions = AgentSessions(), main mainModel: Model, worker workerModel: Model,
                         mainProfile: AgentProfile = .main, mcp: MCPMounting? = nil,
                         said: String = "顺便看下天气", selection: String = "", archiver: MemoryArchiver? = nil,
                         screenshots: PointingScreenshots? = nil,
                         releasePointing: (@MainActor (UInt64) -> Void)? = nil) async -> Rig {
        let hub = EventHub(store: store, routes: BuiltinRoutes.table)
        let board = TaskLedger(appSource: BuiltinRoutes.appSource)
        let signal = ChangeSignal()
        signal.watch(board)
        mainModel.notify(signal)
        workerModel.notify(signal)
        let startup = Task { await TaskBoardStartup.run(hub: hub, board: board, onProblem: { _ in }) }
        let feed = ChatFeed()
        signal.watch(feed.objectWillChange)
        let approvals = TaskCardApprover()
        let workers = AgentProfile.builtinWorkers.map {
            WorkerAgentRunner(profile: $0, occupancy: ScreenOccupancy(), model: workerModel, tools: WorkerAgentPoolTests.Tools(),
                              sensors: WorkerAgentPoolTests.Screen(), approvals: approvals, permissions: PermissionState(),
                              frontmostBundleID: { nil }, landing: { $0 })
        }
        let tools = AgentAssembly.mainTools(routes: BuiltinRoutes.table, board: board)
        let main = MainAgentRunner(profile: mainProfile, model: mainModel, tools: tools, status: Panel(), sessions: sessions,
                                   feed: feed, context: InFlightTasksContext(board: board))
        let clearScreenshots: (@MainActor () -> Void)?
        if let screenshots { clearScreenshots = { screenshots.clear() } } else { clearScreenshots = nil }
        let agents = AgentAssembly(.init(hub: hub, board: board, feed: feed, main: main, tools: tools, workers: workers,
                                         approvals: approvals, sessions: sessions, mcp: mcp,
                                         releasePointing: releasePointing ?? { _ in },
                                         clearScreenshots: clearScreenshots, archiver: archiver))
        let capture = UtteranceCapture(transcriber: Transcriber(said), status: Panel(), selectedText: { selection },
                                       onUtterance: { agents.utterance($0) })
        let dictation = HoldingDictation()
        dictation.onChange = { signal.fire() }
        let coordinator = SessionCoordinator(dictation: dictation, agent: capture)
        await agents.start(after: startup)
        return Rig(hub: hub, board: board, feed: feed, main: main, agents: agents, coordinator: coordinator, dictation: dictation,
                   signal: signal)
    }

    private func userTexts(_ request: ModelRequest) -> [String] {
        request.items.compactMap { item -> String? in if case .user(let t) = item { t } else { nil } }
    }

    /// 单独测入口时的信号:入口交完、消息列表变了就发(`onDrained` 多方订阅,测试另登记一条)
    private func entrySignal(_ entries: InputEntries, _ feed: ChatFeed) -> ChangeSignal {
        let signal = ChangeSignal()
        signal.watch(feed.objectWillChange)
        entries.onDrained { signal.fire() }
        return signal
    }

    @Test("MCP 出了问题让主 Agent 知道:挂了这个 server、正在跑,下一步读到一句事实;同一件在窗口内不重复插;窗口内另一件照插")
    func mcpProblemReachesMain() async throws {
        let url = TestTempRoot.url
            .appendingPathComponent("vela-assembly-mcp-\(UUID().uuidString)").appendingPathComponent("mcp.json")
        let mounting = MCPMounting(configURL: url) { _ in }
        let profile = AgentProfile(id: "main", summary: "主", systemPrompt: "你是测试", mcpServers: ["lab"])
        let mainModel = Model([MainAgentNodeTests.call("search_history", ["query": "x"]),
                               MainAgentNodeTests.call("search_history", ["query": "y"]),
                               WorkerAgentPoolTests.say("查好了")], holding: [2])
        let rig = await makeRig(store: .inMemory(), main: mainModel, worker: Model([WorkerAgentPoolTests.say("x")]),
                                mainProfile: profile, mcp: mounting)
        rig.main.receive(MainAgentInput.person(id: "event:1", source: .text, transcript: "你好"))
        try await rig.until { mainModel.requests.count == 1 }
        // 第一次:进插队格,下一步读到
        rig.agents.noteMCPProblem(MCPProblem(server: "lab", kind: .failedToStart, message: "没启动好(x),2秒后再试"))
        mainModel.release(2)
        try await rig.until { mainModel.requests.count == 2 }
        #expect(userTexts(mainModel.requests[1]).last
            == "〔系统 · MCP server「lab」〕\nMCP server「lab」没启动好(x),2秒后再试,挂载它的工具这次没挂上。")
        // 同一件事再来:半个钟内不重复;换一种事(进程退出)是另一件,照插
        rig.agents.noteMCPProblem(MCPProblem(server: "lab", kind: .failedToStart, message: "没启动好(x),4秒后再试"))
        rig.agents.noteMCPProblem(MCPProblem(server: "lab", kind: .crashed, message: "进程退出了"))
        await rig.main.settle()
        let third = userTexts(mainModel.requests[2])
        #expect(third.last
            == "〔系统 · MCP server「lab」〕\nMCP server「lab」进程退出了,它的工具现在用不了,要等它重新连上。")
        // 同一件事只插过一次:这里只有第 2 步读到的那条,没有第二回插的
        #expect(third.filter { $0.contains("没启动好") }.count == 1)
    }

    @Test("MCP 出了问题,主 Agent 没挂这个 server、或没在跑:不插话")
    func mcpProblemSkippedForMain() async throws {
        let mainModel = Model([WorkerAgentPoolTests.say("好")], holding: [1])
        let rig = await makeRig(store: .inMemory(), main: mainModel, worker: Model([WorkerAgentPoolTests.say("x")]))
        let problem = MCPProblem(server: "lab", kind: .crashed, message: "进程退出了")
        rig.agents.noteMCPProblem(problem) // 空闲
        #expect(rig.main.pendingInputIDs.isEmpty)
        rig.main.receive(MainAgentInput.person(id: "event:1", source: .text, transcript: "你好"))
        try await rig.until { mainModel.requests.count == 1 }
        rig.agents.noteMCPProblem(problem) // 在跑,但内建的 main 不挂 lab
        #expect(rig.main.pendingInputIDs.isEmpty)
        mainModel.release(1)
        await rig.main.settle()
    }

    @Test("主 Agent 侧的插话节流:插话成功才记时刻——没插进去的,同一件事再报照放;窗口内拦、窗口外放;别的事不受影响")
    func steerThrottleMarksOnlyOnSuccess() {
        var throttle = SteerThrottle()
        let now = Date()
        #expect(throttle.shouldSteer(key: "lab:failedToStart", now: now))
        // 第一次没插进去(这一轮刚好收尾、没放进插队格):不记时刻,同一件事再报照放
        #expect(throttle.shouldSteer(key: "lab:failedToStart", now: now))
        throttle.mark(key: "lab:failedToStart", at: now)
        // 插进去了:窗口内不再放,窗口外放
        #expect(!throttle.shouldSteer(key: "lab:failedToStart", now: now.addingTimeInterval(1_799)))
        #expect(throttle.shouldSteer(key: "lab:failedToStart", now: now.addingTimeInterval(1_801)))
        #expect(throttle.shouldSteer(key: "lab:crashed", now: now)) // 另一件事不受影响
    }

    @Test("接上记忆:看板重放完开始跟着写任务档案,主 Agent 的检查点入账交给记忆存一份")
    func wiresMemoryArchiver() async throws {
        let memory = MemoryStore(directory: TestTempRoot.url.appendingPathComponent("vela-assembly-memory-\(UUID().uuidString)"))
        let archiver = MemoryArchiver(store: memory)
        let rig = await makeRig(store: .inMemory(), main: Model([WorkerAgentPoolTests.say("好")]),
                                worker: Model([WorkerAgentPoolTests.say("x")]), archiver: archiver)
        let body = { (json: String) in Data(json.utf8) }
        try rig.board.apply(TaskBoardEvent(seq: 1, type: "task.desktop", subject: "t-1", source: "main", recordedAt: 1_765_500_000,
                                           body: body(#"{"instruction":"建备忘录"}"#)))
        try rig.board.apply(TaskBoardEvent(seq: 2, type: "task.completed", subject: "t-1", source: "desktop",
                                           recordedAt: 1_765_500_009, body: body(#"{"conclusion":"建好了"}"#)))
        await archiver.waitUntilDrained() // 跟随看板是同步排队的:apply 返回时已排上,等队列做完即可
        #expect(memory.taskArchive(taskID: "t-1")?.conclusion == "建好了")
        let report = try #require(rig.main.onCheckpointRecorded)
        report(CheckpointRecord(journalID: "j-1", ledgerSeq: 7, text: "检查点", recordedAt: Date(timeIntervalSince1970: 1_765_500_000)))
        await archiver.waitUntilDrained() // 检查点回调当场排进队列
        #expect(memory.hasCheckpoint(journalID: "j-1", ledgerSeq: 7))
    }

    @Test("按住热键说一句:作为事件进主 Agent 的插队格,不取消正在跑的运行;按住听写热键,主 Agent 照跑")
    func utteranceSteersRunningMain() async throws {
        let mainModel = Model([MainAgentNodeTests.call("search_history", ["query": "x"]), WorkerAgentPoolTests.say("好")],
                              holding: [1])
        let rig = await makeRig(store: .inMemory(), main: mainModel, worker: Model([WorkerAgentPoolTests.say("x")]))
        rig.agents.entries.typed("先查查")
        try await rig.until { mainModel.requests.count == 1 }
        // 按住听写热键:会话协调器开听写,主 Agent 不受影响
        rig.coordinator.press(.dictation)
        try await rig.until { rig.dictation.ran }
        rig.coordinator.release(.dictation)
        await rig.coordinator.waitForIdle()
        #expect(rig.main.isRunning)
        // 按住 Agent 热键说一句:收音这一场结束即交出,主 Agent 照跑,下一步读到这句话
        rig.coordinator.press(.agent)
        rig.coordinator.release(.agent)
        await rig.coordinator.waitForIdle()
        #expect(rig.main.isRunning)
        try await rig.until { rig.feed.messages.contains { $0.kind == .user("顺便看下天气", .voice) && $0.mark == .pending } }
        mainModel.release(1)
        await rig.main.settle()
        #expect(mainModel.requests.count == 2)
        #expect(userTexts(mainModel.requests[1]).last?.hasSuffix("用户说:「顺便看下天气」") == true)
    }

    @Test("选区随这句话带走:主 Agent 的账上有选中的文字(标明是资料),可以照抄派给改写")
    func selectionTravelsWithUtterance() async throws {
        let mainModel = Model([WorkerAgentPoolTests.say("好")])
        let rig = await makeRig(store: .inMemory(), main: mainModel, worker: Model([WorkerAgentPoolTests.say("x")]),
                                said: "改正式些", selection: "随便写的一段")
        rig.coordinator.press(.agent)
        rig.coordinator.release(.agent)
        try await rig.until { mainModel.requests.count == 1 }
        await rig.main.settle()
        let text = try #require(userTexts(mainModel.requests[0]).last)
        #expect(text.hasPrefix("〔语音 · event:"))
        #expect(text.contains("用户说:「改正式些」\n用户选中的文字(原样夹在两行 ⟦"))
        #expect(text.contains("\n随便写的一段\n⟦"))
    }

    @Test("选区超限从入口到入账:原话照交,账上写明选了多少字、没带上,选区原文不进账")
    func oversizedSelectionEndToEnd() async throws {
        let mainModel = Model([WorkerAgentPoolTests.say("好")])
        let long = String(repeating: "字", count: UtteranceCapture.selectionLimit + 1)
        let rig = await makeRig(store: .inMemory(), main: mainModel, worker: Model([WorkerAgentPoolTests.say("x")]),
                                said: "改正式些", selection: long)
        rig.coordinator.press(.agent)
        rig.coordinator.release(.agent)
        try await rig.until { mainModel.requests.count == 1 }
        await rig.main.settle()
        let text = try #require(userTexts(mainModel.requests[0]).last)
        #expect(text.contains("用户说:「改正式些」"))
        #expect(text.contains("选中了 \(long.count) 字,超过上限,没带上"))
        #expect(!text.contains(long))
    }

    @Test("事件日志没收下:「待发送」改标「未处理」并提示;开着时没收下的也补一条「未处理」")
    func rejectedByHubMarkedUnprocessed() async throws {
        let began = Date()
        let hub = EventHub(unavailable: "测试", routes: BuiltinRoutes.table)
        let feed = ChatFeed()
        let entries = InputEntries(hub: hub, feed: feed)
        let signal = entrySignal(entries, feed)
        entries.typed("攒着的")
        entries.open()
        try await signal.until { entries.isDrained }
        entries.typed("开着时的")
        try await signal.until { entries.isDrained && feed.messages.count == 4 }
        #expect(feed.messages.map(\.mark) == [.unprocessed, nil, .unprocessed, nil])
        #expect(feed.messages.map { $0.time.map { (began.addingTimeInterval(-1)...Date()).contains($0) } } == [true, nil, true, nil]) // 说的那一刻
        #expect(feed.messages.first?.kind == .user("攒着的", .text))
        #expect(feed.messages.dropFirst(2).first?.kind == .user("开着时的", .text))
        #expect(feed.messages.contains { if case .notice(let n) = $0.kind { n.contains("攒着的") } else { false } })
    }

    @Test("启动超时还没开:攒着的标「未处理」并提示,之后开了也不再发")
    func heldExpireOnStartupTimeout() async throws {
        let store = EventStore.inMemory()
        let hub = EventHub(store: store, routes: BuiltinRoutes.table)
        let feed = ChatFeed()
        let entries = InputEntries(hub: hub, feed: feed)
        let signal = entrySignal(entries, feed)
        entries.typed("一")
        entries.expireHeld(after: .zero)
        try await signal.until { entries.isDrained }
        #expect(feed.messages.first?.mark == .unprocessed)
        #expect(feed.messages.contains { if case .notice = $0.kind { true } else { false } })
        entries.open()
        entries.typed("二")
        try await signal.until { entries.isDrained } // 交完 = hub 已收下(写进日志库)
        #expect(try store.events(ofType: "input.typed").events.map(\.summary) == ["二"])
    }

    @Test("两类 Agent 接上之前入口不收:先攒着,开了按先后发出")
    func entriesHeldUntilOpen() async throws {
        let store = EventStore.inMemory()
        let hub = EventHub(store: store, routes: BuiltinRoutes.table)
        let feed = ChatFeed()
        let entries = InputEntries(hub: hub, feed: feed)
        let signal = entrySignal(entries, feed)
        entries.typed("一")
        entries.typed("二")
        // 没开时连队尾都不排(同步判断),不用等一段时间证明「没发」
        #expect(!entries.isDrained)
        #expect(try store.events(ofType: "input.typed").events.isEmpty)
        #expect(feed.messages.map(\.mark) == [.unsent, .unsent])
        entries.open()
        try await signal.until { entries.isDrained && feed.messages.isEmpty } // 交完(hub 已收下);「待发送」那两条撤下
        #expect(try store.events(ofType: "input.typed").events.map(\.summary) == ["一", "二"])
    }

    @Test("重启:补发的失败事件叫醒主 Agent 如实转述;任务卡跟着重放出来的看板走,按任务号在账上对上派活的结果")
    func restartReissuesAndRestoresCards() async throws {
        let directory = TestTempRoot.url.appendingPathComponent("vela-assembly-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("events.sqlite")
        let sessionsRoot = directory.appendingPathComponent("sessions")
        let firstSessions = try AgentSessions(root: sessionsRoot) { _ in }
        // 上一个进程:派了一件,干活 Agent 一直没做完
        let firstMain = Model([MainAgentNodeTests.dispatch("desktop", "建备忘录"), WorkerAgentPoolTests.say("派了")])
        let stuckWorker = Model([WorkerAgentPoolTests.say("x")], holding: [1])
        let first = await makeRig(store: try EventStore(url: url), sessions: firstSessions, main: firstMain, worker: stuckWorker)
        first.agents.entries.typed("建备忘录")
        try await first.until { first.board.allCards.first?.column == .running }
        await first.main.settle()
        let taskID = try #require(first.board.allCards.first?.taskID)
        // 上一个进程退出:主 Agent 的对话先落盘,写盘的句柄放开
        if let session = first.main.session { await firstSessions.retire(session) }

        // 重启
        let sessions = try AgentSessions(root: sessionsRoot) { _ in }
        let secondMain = Model([WorkerAgentPoolTests.say("上次那件没做完,进程重启了")])
        let second = await makeRig(store: try EventStore(url: url), sessions: sessions, main: secondMain,
                                   worker: Model([WorkerAgentPoolTests.say("x")]))
        #expect(second.board.card(taskID: taskID)?.column == .failed)
        #expect(second.board.card(taskID: taskID)?.steps.isEmpty == true)
        try await second.until { secondMain.requests.count == 1 }
        #expect(userTexts(secondMain.requests[0]).last?.hasPrefix("〔任务结果 · 任务 \(taskID) 失败〕\n原因:进程重启") == true)
        await second.main.settle()
        #expect(second.feed.messages.contains { $0.kind == .task(taskID: taskID) })
        try await second.until { second.feed.tasks[taskID]?.stage == .failed }
        stuckWorker.release(1)
    }

    @Test("启动恢复不等看板启动:组装一建好就接回上一场对话、回填历史;启动期攒着的话标「待发送」排在历史之后")
    func restoreBeforeBoardStartup() async throws {
        let dir = TestTempRoot.url.appendingPathComponent("vela-early-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let root = dir.appendingPathComponent("sessions")
        let firstSessions = try AgentSessions(root: root) { _ in }
        let earlier = MainAgentRunner(model: Model([WorkerAgentPoolTests.say("以前的回答")]), tools: FakeTools(), status: Panel(),
                                      sessions: firstSessions)
        earlier.receive(.person(id: "event:1", source: .text, transcript: "以前的话"))
        await earlier.settle()
        if let session = earlier.session { await firstSessions.retire(session) }

        let sessions = try AgentSessions(root: root) { _ in }
        let hub = EventHub(store: .inMemory(), routes: BuiltinRoutes.table)
        let board = TaskLedger(appSource: BuiltinRoutes.appSource)
        let feed = ChatFeed()
        let tools = AgentAssembly.mainTools(routes: BuiltinRoutes.table, board: board)
        let main = MainAgentRunner(model: Model([WorkerAgentPoolTests.say("x")]), tools: tools, status: Panel(), sessions: sessions,
                                   feed: feed)
        let agents = AgentAssembly(.init(hub: hub, board: board, feed: feed, main: main, tools: tools, workers: [],
                                         approvals: TaskCardApprover(), sessions: sessions, releasePointing: { _ in }))
        agents.entries.typed("启动时说的") // 看板还没启动,入口没开
        #expect(feed.loading == [.messages, .tasks]) // 还在取:空着不等于没有
        await agents.recovered.value
        #expect(feed.loading == [.tasks])
        #expect(main.session != nil)
        #expect(feed.messages.map(\.kind) == [.user("以前的话", .text), .assistant("以前的回答"), .user("启动时说的", .text)])
        #expect(feed.messages.last?.mark == .unsent)
    }

    struct FakeTools: ToolExecuting {
        let specs: [ToolSpec] = []
        func execute(_ call: ToolCall) async throws -> ToolResult { .success("") }
    }

    @Test("指点截图的槽在全部收尾时清空:这句话没引发任何观察,图不留给以后不相干的任务")
    func staleScreenshotClearedWhenSettled() async throws {
        let shots = PointingScreenshots()
        shots.publish(Data([1])) // 话交出去了,图停在槽里等观察
        let rig = await makeRig(store: .inMemory(), main: Model([WorkerAgentPoolTests.say("好")]),
                                worker: Model([WorkerAgentPoolTests.say("x")]), screenshots: shots)
        #expect(rig.feed.loading.isEmpty) // 启动走完,没有上一场对话也算取完:不能一直停在骨架屏
        rig.agents.settlePointing() // 主 Agent 闲、看板没有在途任务、入口交完
        #expect(shots.take() == nil)
    }

    @Test("指点钉按批移交:第二句认新先放第一句已交出的,全收尾剩下的也放;各放一次")
    func pointingPinsReleasedPerOwner() async throws {
        var released: [UInt64] = []
        let rig = await makeRig(store: .inMemory(), main: Model([WorkerAgentPoolTests.say("好"), WorkerAgentPoolTests.say("好")]),
                                worker: Model([WorkerAgentPoolTests.say("x")]),
                                releasePointing: { released.append($0) })
        let first = rig.agents.pins.nextOwner()
        let second = rig.agents.pins.nextOwner()
        rig.agents.utterance(CapturedUtterance(transcript: "一", said: "用户说:「一」", selection: "", pointedCount: 2, pointedOwner: first))
        rig.agents.utterance(CapturedUtterance(transcript: "二", said: "用户说:「二」", selection: "", pointedCount: 1, pointedOwner: second))
        // 两句都已交出:第一句的钉在第二句认新时先放(或全收尾时一起放),第二句的等全收尾;
        // 放的时机由入口交完与主 Agent 收尾驱动,实现退化、放不完时到上限报红,不挂死
        let settled = await TestWaits.untilOnMain { released.count >= 2 }
        #expect(settled && released == [first, second])
    }
}
