import Foundation
import Testing
@testable import AgentCore
@testable import EventCore
@testable import Session
import StatusSurface
@testable import TaskBoard
@testable import Vela

/// 用户对 Agent 的操作(ADR-0024 4.4):停止只停主 Agent 与收音、对话窗口语音按钮不取消主 Agent、Esc 什么时候占着、
/// 重新开始在跑时提示、发文字切不回原应用照发、指点什么时候放。
@MainActor
@Suite("AgentCommands", .timeLimit(.minutes(1)))
struct AgentCommandsTests {
    typealias Model = WorkerAgentPoolTests.Model

    final class Panel: StatusPresenting {
        var onGateDecision: (@MainActor (Bool) -> Void)?
        var shown: [SessionPhase] = []
        func show(_ phase: SessionPhase) { shown.append(phase) }
    }

    /// 不理会取消的请求尾部状态(某步不响应取消):放行前一直不返回(挂在闸门上,不轮询)
    final class StubbornContext: RuntimeContextProviding, @unchecked Sendable {
        private let lock = NSLock()
        private var calls = 0
        private let gate = TestGate()
        /// 每 render 一次发一次
        let signal = ChangeSignal()
        var renders: Int { lock.withLock { calls } }
        func release() async { await gate.open() }
        func render() async -> String {
            lock.withLock { calls += 1 }
            signal.fire()
            await gate.wait()
            return ""
        }
    }

    final class Escape {
        var log: [Bool] = [] { didSet { onChange?() } }
        var onChange: (() -> Void)?
    }

    struct Rig {
        let store: EventStore
        let board: TaskLedger
        let feed: ChatFeed
        let main: MainAgentRunner
        let coordinator: SessionCoordinator
        let commands: AgentCommands
        /// 语音、打字两个入口(对话窗口发文字走 `sendTyped`)
        let entries: InputEntries
        let escape: Escape
        let panel: Panel
        /// 看板、消息列表、模型请求、Esc 占用一变就发
        let signal: ChangeSignal

        /// 等到条件成立(见 `ChangeSignal`)
        @MainActor func until(_ condition: () -> Bool) async { await signal.until(condition) }
    }

    private func makeRig(main mainModel: any LanguageModel, worker: Model = Model([WorkerAgentPoolTests.say("x")]),
                         context: (any RuntimeContextProviding)? = nil, stuckTimeout: Duration = .seconds(2),
                         returnFocus: @escaping @MainActor () async -> Bool = { true }) async -> Rig {
        let store = EventStore.inMemory()
        let hub = EventHub(store: store, routes: BuiltinRoutes.table)
        let board = TaskLedger(appSource: BuiltinRoutes.appSource)
        let signal = (context as? StubbornContext)?.signal ?? ChangeSignal()
        signal.watch(board)
        (mainModel as? Model)?.notify(signal)
        worker.notify(signal)
        let startup = Task { await TaskBoardStartup.run(hub: hub, board: board, onProblem: { _ in }) }
        let feed = ChatFeed()
        signal.watch(feed.objectWillChange)
        let approvals = TaskCardApprover()
        let workers = AgentProfile.builtinWorkers.map {
            WorkerAgentRunner(profile: $0, model: worker, tools: WorkerAgentPoolTests.Tools(),
                              sensors: WorkerAgentPoolTests.Screen(), approvals: approvals, frontmostBundleID: { nil })
        }
        let tools = AgentAssembly.mainTools(routes: BuiltinRoutes.table, board: board)
        let panel = Panel()
        let main = MainAgentRunner(model: mainModel, tools: tools, status: panel, feed: feed,
                                   context: context ?? InFlightTasksContext(board: board))
        let agents = AgentAssembly(.init(hub: hub, board: board, feed: feed, main: main, tools: tools, workers: workers,
                                         approvals: approvals, journal: nil, releasePointing: {},
                                         returnFocus: returnFocus))
        let coordinator = SessionCoordinator(dictation: AgentAssemblyTests.HoldingDictation(),
                                             agent: AgentAssemblyTests.HoldingDictation())
        let escape = Escape()
        escape.onChange = { signal.fire() }
        let commands = AgentCommands(coordinator: coordinator, main: main, status: panel,
                                     setEscape: { escape.log.append($0) }, stuckTimeout: stuckTimeout)
        coordinator.onActivityChanged = { [weak commands] _ in commands?.refreshEscape() }
        main.onAnsweringPersonChanged = { [weak commands] _ in commands?.refreshEscape() }
        await agents.start(after: startup)
        return Rig(store: store, board: board, feed: feed, main: main, coordinator: coordinator, commands: commands,
                   entries: agents.entries, escape: escape, panel: panel, signal: signal)
    }


    @Test("Esc / 点按:停主 Agent 这一轮,在跑的任务照常做完,结果回来照常转述")
    func interruptAllKeepsTasks() async {
        let hold = AssistantMessage(text: "", calls: [])
        let mainModel = Model([MainAgentNodeTests.dispatch("desktop", "建备忘录"), hold, WorkerAgentPoolTests.say("好了")],
                              holding: [2])
        let worker = Model([WorkerAgentPoolTests.say("建好了")], holding: [1])
        let rig = await makeRig(main: mainModel, worker: worker)
        rig.entries.sendTyped("建备忘录")
        await rig.until { mainModel.requests.count == 2 && rig.board.allCards.first?.column == .running }
        rig.commands.interruptAll()
        await rig.main.settle()
        #expect(!rig.main.isRunning)
        #expect(rig.board.allCards.first?.column == .running)
        worker.release(1)
        await rig.until { rig.board.allCards.first?.column == .completed && mainModel.requests.count == 3 }
        await rig.main.settle()
    }

    @Test("对话窗口的语音按钮开收音:主 Agent 照跑")
    func chatVoiceKeepsMain() async {
        let mainModel = Model([WorkerAgentPoolTests.say("好")], holding: [1])
        let rig = await makeRig(main: mainModel)
        rig.entries.sendTyped("先做着")
        await rig.until { mainModel.requests.count == 1 }
        var ended = false
        rig.coordinator.runChatVoice({ release in await release.wait() }, onEnded: { ended = true })
        rig.coordinator.finishChatVoice()
        await rig.coordinator.waitForIdle()
        #expect(ended)
        #expect(rig.main.isRunning)
        mainModel.release(1)
        await rig.main.settle()
    }

    @Test("Esc 只在回应用户的话时占着:打字那轮占、收尾放;任务结果开的转述轮不占")
    func escapeFollowsPersonTurns() async {
        let mainModel = Model([MainAgentNodeTests.dispatch("desktop", "建备忘录"), WorkerAgentPoolTests.say("派了"),
                               WorkerAgentPoolTests.say("建好了")])
        let worker = Model([WorkerAgentPoolTests.say("建好了")], holding: [1])
        let rig = await makeRig(main: mainModel, worker: worker)
        rig.entries.sendTyped("建备忘录")
        await rig.until { mainModel.requests.count == 2 }
        await rig.main.settle()
        #expect(rig.escape.log == [true, false])
        worker.release(1)
        await rig.until { mainModel.requests.count == 3 }
        await rig.main.settle()
        #expect(rig.escape.log == [true, false])  // 转述那一轮没占
        // 收音会话也占
        rig.coordinator.press(.dictation)
        rig.coordinator.release(.dictation)
        await rig.coordinator.waitForIdle()
        #expect(rig.escape.log == [true, false, true, false])
    }

    @Test("停了之后同一次运行迟迟不收尾(某步不响应取消):过了时限先放掉 Esc")
    func watchdogReleasesEscape() async {
        let stubborn = StubbornContext()
        let rig = await makeRig(main: Model([WorkerAgentPoolTests.say("好")]), context: stubborn, stuckTimeout: .milliseconds(20))
        rig.entries.sendTyped("做点事")
        await rig.until { stubborn.renders == 1 }
        #expect(rig.escape.log == [true])
        rig.commands.interruptAll()
        await rig.until { rig.escape.log.last == false }
        #expect(rig.main.isRunning)  // 确实还卡着
        await stubborn.release()
        await rig.main.settle()
    }

    @Test("主 Agent 在跑时重新开始:不做,浮窗提示先停下来")
    func startOverBusy() async {
        let mainModel = Model([WorkerAgentPoolTests.say("好")], holding: [1])
        let rig = await makeRig(main: mainModel)
        rig.entries.sendTyped("做着")
        await rig.until { mainModel.requests.count == 1 }
        await rig.commands.startOver()
        #expect(rig.panel.shown.last == .error("正在进行中:先按 Esc 停下来,再重新开始"))
        mainModel.release(1)
        await rig.main.settle()
    }

    @Test("发文字:切不回原应用照发、出提示;切焦点排在同一条队尾上,连发不乱序")
    func sendTypedKeepsOrder() async throws {
        let gate = TestGate()
        var first = true
        let mainModel = Model([WorkerAgentPoolTests.say("好")])
        let rig = await makeRig(main: mainModel, returnFocus: {
            guard first else { return true }
            first = false
            await gate.wait()  // 第一句切焦点切得慢
            return false
        })
        rig.entries.sendTyped("一")
        rig.entries.sendTyped("二")
        await gate.waitUntilWaiting()
        #expect(try rig.store.events(ofType: "input.typed").events.isEmpty)  // 第一句还在切焦点,第二句没越过它
        await gate.open()
        // 两句都到了主 Agent(消息列表上出现)时,日志库里一定已有这两条(先写日志库、再投递)
        await rig.until { ["一", "二"].allSatisfy { text in rig.feed.messages.contains { $0.kind == .user(text, .text) } } }
        #expect(try rig.store.events(ofType: "input.typed").events.map(\.summary) == ["一", "二"])
        #expect(rig.feed.messages.contains { $0.kind == .notice("没能切回原来的应用:「一」照常发出,前台仍是对话窗口") })
        await rig.main.settle()
    }

    @Test("指点钉到这件事做完:主 Agent 闲着、没有在途任务、入口也交完了才放")
    func pointingPins() {
        var released = 0
        let pins = PointingPins(release: { released += 1 })
        pins.releaseIfSettled(mainRunning: false, tasksInFlight: false, entriesDrained: true)
        #expect(released == 0)  // 没钉着
        pins.hold(2)
        pins.releaseIfSettled(mainRunning: false, tasksInFlight: false, entriesDrained: false)
        pins.releaseIfSettled(mainRunning: true, tasksInFlight: false, entriesDrained: true)
        pins.releaseIfSettled(mainRunning: false, tasksInFlight: true, entriesDrained: true)
        #expect(released == 0)
        pins.releaseIfSettled(mainRunning: false, tasksInFlight: false, entriesDrained: true)
        #expect(released == 1)
        pins.hold(1)
        pins.replaceBeforeNewPointing()  // 下一句带指点:旧的先放
        #expect(released == 2)
        pins.hold(0)
        pins.releaseIfSettled(mainRunning: false, tasksInFlight: false, entriesDrained: true)
        #expect(released == 2)
    }
}

/// 可控闸门:等的一方停在 `wait()`,测试确认它已经停住(`waitUntilWaiting`)再放行
actor TestGate {
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var watchers: [CheckedContinuation<Void, Never>] = []
    private var isOpen = false

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
            watchers.forEach { $0.resume() }
            watchers = []
        }
    }

    func waitUntilWaiting() async {
        guard waiters.isEmpty else { return }
        await withCheckedContinuation { watchers.append($0) }
    }

    func open() {
        isOpen = true
        waiters.forEach { $0.resume() }
        waiters = []
    }
}
