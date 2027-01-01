import AppKit
import ScreenContext
import StatusSurface
import SwiftUI
import Testing
import TestWaits
@testable import AgentCore
@testable import EventCore
@testable import Session
@testable import TaskBoard
@testable import Vela

/// 用户对 Agent 的操作(ADR-0024 4.4):停止只停主 Agent 与收音、对话窗口语音按钮不取消主 Agent、Esc 什么时候占着、
/// 重新开始在跑时提示、发文字不交还焦点、连发按序、指点什么时候放。
@MainActor
@Suite("AgentCommands", .timeLimit(.minutes(5)))
struct AgentCommandsTests {
    typealias Model = WorkerAgentPoolTests.Model

    final class Panel: StatusPresenting {
        var gateChoices: GateChoices?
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
        @MainActor func until(_ condition: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async throws {
            try await signal.until(condition, sourceLocation: sourceLocation)
        }
    }

    private func makeRig(main mainModel: any LanguageModel, worker: Model = Model([WorkerAgentPoolTests.say("x")]),
                         context: (any RuntimeContextProviding)? = nil, stuckTimeout: Duration = .seconds(2)) async -> Rig {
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
            WorkerAgentRunner(profile: $0, occupancy: ScreenOccupancy(), model: worker, tools: WorkerAgentPoolTests.Tools(),
                              sensors: WorkerAgentPoolTests.Screen(), approvals: approvals, permissions: PermissionState(), frontmostBundleID: { nil },
                              landing: { $0 })
        }
        let tools = AgentAssembly.mainTools(routes: BuiltinRoutes.table, board: board)
        let panel = Panel()
        let main = MainAgentRunner(model: mainModel, tools: tools, status: panel, feed: feed,
                                   context: context ?? InFlightTasksContext(board: board))
        let agents = AgentAssembly(.init(hub: hub, board: board, feed: feed, main: main, tools: tools, workers: workers,
                                         approvals: approvals, sessions: AgentSessions(), releasePointing: { _ in }))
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
    func interruptAllKeepsTasks() async throws {
        let hold = AssistantMessage(text: "", calls: [])
        let mainModel = Model([MainAgentNodeTests.dispatch("desktop", "建备忘录"), hold, WorkerAgentPoolTests.say("好了")],
                              holding: [2])
        let worker = Model([WorkerAgentPoolTests.say("建好了")], holding: [1])
        let rig = await makeRig(main: mainModel, worker: worker)
        rig.entries.sendTyped("建备忘录")
        try await rig.until { mainModel.requests.count == 2 && rig.board.allCards.first?.column == .running }
        rig.commands.interruptAll()
        await rig.main.settle()
        #expect(!rig.main.isRunning)
        #expect(rig.board.allCards.first?.column == .running)
        worker.release(1)
        try await rig.until { rig.board.allCards.first?.column == .completed && mainModel.requests.count == 3 }
        await rig.main.settle()
    }

    @Test("对话窗口的语音按钮开收音:主 Agent 照跑")
    func chatVoiceKeepsMain() async throws {
        let mainModel = Model([WorkerAgentPoolTests.say("好")], holding: [1])
        let rig = await makeRig(main: mainModel)
        rig.entries.sendTyped("先做着")
        try await rig.until { mainModel.requests.count == 1 }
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
    func escapeFollowsPersonTurns() async throws {
        let mainModel = Model([MainAgentNodeTests.dispatch("desktop", "建备忘录"), WorkerAgentPoolTests.say("派了"),
                               WorkerAgentPoolTests.say("建好了")])
        let worker = Model([WorkerAgentPoolTests.say("建好了")], holding: [1])
        let rig = await makeRig(main: mainModel, worker: worker)
        rig.entries.sendTyped("建备忘录")
        try await rig.until { mainModel.requests.count == 2 }
        await rig.main.settle()
        #expect(rig.escape.log == [true, false])
        worker.release(1)
        try await rig.until { mainModel.requests.count == 3 }
        await rig.main.settle()
        #expect(rig.escape.log == [true, false]) // 转述那一轮没占
        // 收音会话也占
        rig.coordinator.press(.dictation)
        rig.coordinator.release(.dictation)
        await rig.coordinator.waitForIdle()
        #expect(rig.escape.log == [true, false, true, false])
    }

    @Test("人在别的应用里时,打字的那一轮不占 Esc:那边按 Esc 停不掉它;回到对话窗口才占")
    func escapeLeftAloneInOtherApps() async throws {
        let mainModel = Model([WorkerAgentPoolTests.say("好")], holding: [1])
        let rig = await makeRig(main: mainModel)
        var inFront = false
        rig.commands.isChatInFront = { inFront }
        rig.entries.sendTyped("做着")
        try await rig.until { mainModel.requests.count == 1 }
        #expect(!rig.commands.claimsEscape)
        #expect(!rig.escape.log.contains(true))
        inFront = true
        rig.commands.refreshEscape()
        #expect(rig.escape.log.last == true)
        mainModel.release(1)
        await rig.main.settle()
        #expect(rig.escape.log.last == false)
    }

    @Test("停了之后同一次运行迟迟不收尾(某步不响应取消):过了时限先放掉 Esc")
    func watchdogReleasesEscape() async throws {
        let stubborn = StubbornContext()
        let rig = await makeRig(main: Model([WorkerAgentPoolTests.say("好")]), context: stubborn, stuckTimeout: .milliseconds(20))
        rig.entries.sendTyped("做点事")
        try await rig.until { stubborn.renders == 1 }
        #expect(rig.escape.log == [true])
        rig.commands.interruptAll()
        try await rig.until { rig.escape.log.last == false }
        #expect(rig.main.isRunning) // 确实还卡着
        await stubborn.release()
        await rig.main.settle()
    }

    @Test("对话窗口的指点胶囊开着:全局 Esc 被接管(不打断);同一状态点停止照常打断;关掉后 Esc 照常打断")
    func capsuleOpenInterceptsEscape() async throws {
        // 两段各持一个请求(不 hold 的跑得太快,断言前就自己结束了)
        let mainModel = Model([WorkerAgentPoolTests.say("好"), WorkerAgentPoolTests.say("又好")], holding: [1, 2])
        let rig = await makeRig(main: mainModel)
        rig.commands.extraEscClaim = { true }
        rig.commands.escapeIntercept = { true }
        // 胶囊开着:占用为真(没有会话活动也占;AppEnvironment 把 extraEscClaim 接在胶囊上)
        rig.commands.refreshEscape()
        try await rig.until { rig.escape.log == [true] }
        // 主 Agent 跑着,全局 Esc 那一按被接管(关胶囊,不打断)
        rig.entries.sendTyped("做着")
        try await rig.until { mainModel.requests.count == 1 }
        rig.commands.escapePressed(unloadArmed: { false })
        #expect(rig.main.isRunning)
        // 同一状态点停止(状态浮窗钮、手机 Stop、Agent 键点按这一路):照常打断——点按 = 停,不被劫持成关胶囊
        rig.commands.interruptAll()
        try await rig.until { !rig.main.isRunning }
        mainModel.release(1)
        await rig.main.settle()
        // 关掉胶囊:全局 Esc 不再被接管,照常打断(占用跟着会话收走)
        rig.commands.extraEscClaim = { false }
        rig.commands.escapeIntercept = { false }
        rig.entries.sendTyped("再做一件")
        try await rig.until { mainModel.requests.count == 2 }
        rig.commands.escapePressed(unloadArmed: { false })
        try await rig.until { !rig.main.isRunning }
        try await rig.until { rig.escape.log.last == false }
        mainModel.release(2)
        await rig.main.settle()
    }

    @Test("主 Agent 在跑时重新开始:不做,浮窗提示先停下来")
    func startOverBusy() async throws {
        let mainModel = Model([WorkerAgentPoolTests.say("好")], holding: [1])
        let rig = await makeRig(main: mainModel)
        rig.entries.sendTyped("做着")
        try await rig.until { mainModel.requests.count == 1 }
        await rig.commands.startOver()
        #expect(rig.panel.shown.last == .error("正在进行中:先按 Esc 停下来,再重新开始"))
        mainModel.release(1)
        await rig.main.settle()
    }

    @Test("菜单里的「重新开始对话」:主 Agent 在跑时是灰的,闲下来又能点,点了就重新开始")
    func startOverMenuItem() async throws {
        _ = NSApplication.shared
        let mainModel = Model([WorkerAgentPoolTests.say("好")], holding: [1])
        let rig = await makeRig(main: mainModel)
        var chosen = 0
        let menu = NSHostingMenu(rootView: StartOverMenuButton(feed: rig.feed) { chosen += 1 })
        @MainActor func becomes(enabled: Bool) async -> Bool {
            await TestWaits.untilOnMain { menu.update(); return menu.items.first?.isEnabled == enabled }
        }
        #expect(await becomes(enabled: true))
        rig.entries.sendTyped("做着")
        try await rig.until { mainModel.requests.count == 1 }
        #expect(await becomes(enabled: false))
        mainModel.release(1)
        await rig.main.settle()
        // 不用等菜单打开就得变回来:打开那一刻才改,系统已经照旧的画了
        #expect(await becomes(enabled: true))
        menu.performActionForItem(at: 0)
        #expect(chosen == 1)
    }

    @Test("/resume:在跑时提示先停;找不到那段旧对话时提示")
    func resumeBusyAndMissing() async throws {
        let mainModel = Model([WorkerAgentPoolTests.say("好")], holding: [1])
        let rig = await makeRig(main: mainModel)
        rig.entries.sendTyped("做着")
        try await rig.until { mainModel.requests.count == 1 }
        await rig.commands.resume("20200101-000000-aaaaaa")
        #expect(rig.panel.shown.last == .error("正在进行中,稍后再试"))
        mainModel.release(1)
        await rig.main.settle()
        await rig.commands.resume("20200101-000000-aaaaaa")
        #expect(rig.panel.shown.last == .error("找不到这段旧对话"))
    }

    @Test("/compact:在跑时提示先停;空闲、账短时告知没东西可压")
    func compactBusyAndNothing() async throws {
        let mainModel = Model([WorkerAgentPoolTests.say("好")], holding: [1])
        let rig = await makeRig(main: mainModel)
        rig.entries.sendTyped("做着")
        try await rig.until { mainModel.requests.count == 1 }
        await rig.commands.compact()
        #expect(rig.panel.shown.last == .error("正在进行中:先按 Esc 停下来,再压缩"))
        mainModel.release(1)
        await rig.main.settle()
        await rig.commands.compact()
        #expect(Array(rig.panel.shown.suffix(2)) == [.speaking(text: "对话还短,没有可压缩的"), .idle])
    }

    @Test("/compact:压完告知一句")
    func compactDone() async throws {
        let draft = CheckpointTemplate.sections.enumerated().map { "## \($0.offset + 1). \($0.element)\n无" }.joined(separator: "\n")
        let summarizer = Model([WorkerAgentPoolTests.say(draft)])
        let compaction = SummaryCompaction(slimming: ToolResultSlimming(budget: ContextBudget(windowTokens: 12_000)),
                                           model: summarizer)
        let panel = Panel()
        let main = MainAgentRunner(model: Model([WorkerAgentPoolTests.say("好")]), tools: WorkerAgentPoolTests.Tools(), status: panel,
                                   compactor: compaction)
        let commands = AgentCommands(coordinator: SessionCoordinator(dictation: AgentAssemblyTests.HoldingDictation(),
                                                                     agent: AgentAssemblyTests.HoldingDictation()),
                                     main: main, status: panel, setEscape: { _ in })
        // 窗口 12000(理由与实测数字见 MainAgentManualCompactTests 开头):实测窗口 8000 时,主 Agent 的提示词加一条规则之后
        // 例行压缩就抢在 /compact 之前发生(摘要请求多了一次,手动那次反而报「检查点不比被压的原文小」);提示词后来又长过一次,现在用 12000。
        // 这里一句长话 2400 字,账上约 4800 token;保留尾部是窗口的 16%(1920),装不下一句,有东西可压
        let long = String(repeating: "话", count: 2_400)
        for n in 1...2 {
            main.receive(.person(id: "typed:\(n)", source: .text, transcript: "第\(n)句" + long))
            // 带上限:例行压缩抢在前面、吃掉了被扣住的摘要请求时,settle 永远不返回,套件时限收不回来
            try #require(await TestWaits.finished(Task { await main.settle() }))
        }
        await commands.compact()
        #expect(summarizer.requests.count == 1)
        #expect(Array(panel.shown.suffix(2)) == [.speaking(text: "已压缩对话上下文"), .idle])
    }

    @Test("/compact 进行中占着 Esc;Esc 取消压缩,提示「已取消压缩」、放开 Esc")
    func compactClaimsEscapeAndCancels() async throws {
        let draft = CheckpointTemplate.sections.enumerated().map { "## \($0.offset + 1). \($0.element)\n无" }.joined(separator: "\n")
        let signal = ChangeSignal()
        let summarizer = Model([WorkerAgentPoolTests.say(draft)], holding: [1])
        summarizer.notify(signal)
        let compaction = SummaryCompaction(slimming: ToolResultSlimming(budget: ContextBudget(windowTokens: 12_000)),
                                           model: summarizer)
        let panel = Panel()
        let main = MainAgentRunner(model: Model([WorkerAgentPoolTests.say("好")]), tools: WorkerAgentPoolTests.Tools(), status: panel,
                                   compactor: compaction)
        let escape = Escape()
        let commands = AgentCommands(coordinator: SessionCoordinator(dictation: AgentAssemblyTests.HoldingDictation(),
                                                                     agent: AgentAssemblyTests.HoldingDictation()),
                                     main: main, status: panel, setEscape: { escape.log.append($0) })
        let long = String(repeating: "话", count: 2_400)
        for n in 1...2 {
            main.receive(.person(id: "typed:\(n)", source: .text, transcript: "第\(n)句" + long))
            // 带上限:例行压缩抢在前面、吃掉了被扣住的摘要请求时,settle 永远不返回,套件时限收不回来
            try #require(await TestWaits.finished(Task { await main.settle() }))
        }
        escape.log = []
        let before = try #require(main.session).snapshotEvents()
        let work = Task { await commands.compact() }
        try await signal.until { summarizer.requests.count == 1 }
        #expect(commands.claimsEscape)
        #expect(escape.log == [true])
        commands.interruptAll()
        _ = await TestWaits.finished(work)
        #expect(Array(panel.shown.suffix(2)) == [.speaking(text: "已取消压缩"), .idle])
        #expect(!commands.claimsEscape)
        #expect(escape.log == [true, false])
        // 摘要请求之前先落一条压缩的开始、当没做完的锁用(ADR-0033 第 11.3 节):取消后日志里只多这一条,没有摘要与检查点
        let after = try #require(main.session).snapshotEvents()
        #expect(after.count == before.count + 1)
        if case .compactionStart = after.last?.data {} else {
            Issue.record("取消后日志的最后一条应是压缩的开始,实际是:\(String(describing: after.last?.data))")
        }
    }

    @Test("发文字:不交还焦点(入口不切前台、不出切换提示),连发按先后进日志", .timeLimit(.minutes(5)))
    func sendTypedKeepsOrder() async throws {
        let store = EventStore.inMemory()
        let feed = ChatFeed()
        let entries = InputEntries(hub: EventHub(store: store, routes: BuiltinRoutes.table), feed: feed)
        entries.open()
        // 交完的确定信号:两句都被 hub 收下后 onDrained 才回调(只认第一次全部交完)。
        // 实现退化、交不完时,到上限报红、不再挂住
        _ = await TestWaits.boundedOnMain {
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                var resumed = false
                entries.onDrained {
                    guard !resumed, entries.isDrained else { return }
                    resumed = true
                    done.resume()
                }
                entries.sendTyped("一")
                entries.sendTyped("二")
            }
        }
        #expect(try store.events(ofType: "input.typed").events.map(\.summary) == ["一", "二"])
        #expect(!feed.messages.contains { if case .notice = $0.kind { true } else { false } })
    }

    @Test("指点钉按批归属:新的一句带指点先放之前已交出的批;全收尾放剩下的;count 0 不动;发号绝不复用")
    func pointingPins() {
        var released: [UInt64] = []
        let pins = PointingPins(release: { released.append($0) })
        pins.releaseIfSettled(mainRunning: false, tasksInFlight: false, entriesDrained: true)
        #expect(released.isEmpty) // 没钉着
        let first = pins.nextOwner()
        let second = pins.nextOwner()
        #expect(first != second) // 单调发号,绝不复用
        pins.hold(owner: first, pointedCount: 2)
        pins.releaseIfSettled(mainRunning: false, tasksInFlight: false, entriesDrained: false)
        pins.releaseIfSettled(mainRunning: true, tasksInFlight: false, entriesDrained: true)
        pins.releaseIfSettled(mainRunning: false, tasksInFlight: true, entriesDrained: true)
        #expect(released.isEmpty)
        pins.releaseIfSettled(mainRunning: false, tasksInFlight: false, entriesDrained: true)
        #expect(released == [first])
        pins.hold(owner: second, pointedCount: 1) // 此时没有已交出的旧批:放不掉别的
        #expect(released == [first])
        let third = pins.nextOwner()
        pins.hold(owner: third, pointedCount: 2) // 下一句带指点:第二句已交出的先放
        #expect(released == [first, second])
        pins.hold(owner: pins.nextOwner(), pointedCount: 0) // count 0:不动(third 还钉着,也没放别人)
        pins.releaseIfSettled(mainRunning: false, tasksInFlight: false, entriesDrained: true)
        #expect(released == [first, second, third])
        pins.releaseIfSettled(mainRunning: false, tasksInFlight: false, entriesDrained: true)
        #expect(released == [first, second, third]) // 放过就不再放
    }

    @Test("钉住的一批记下所指的应用(ADR-0051):第一个带 ref 的查到才记;没 ref、查不到不记;放掉清空;新的一批换新的")
    func pointingPinsRecordPointedApp() {
        let notes = FrontmostApp(pid: 55, localizedName: "备忘录")
        let slack = FrontmostApp(pid: 66, localizedName: "Slack")
        let box = PointedAppBox()
        let pins = PointingPins(release: { _ in }, appOfRef: { $0 == "e1" ? notes : ($0 == "e2" ? slack : nil) }, pointedApp: box)
        #expect(box.value == nil)
        pins.hold(owner: pins.nextOwner(), pointedCount: 2, refs: []) // 这一批没认出元素:不记
        #expect(box.value == nil)
        pins.hold(owner: pins.nextOwner(), pointedCount: 1, refs: ["e9"]) // ref 查不到属主:不记
        #expect(box.value == nil)
        pins.hold(owner: pins.nextOwner(), pointedCount: 2, refs: ["e1", "e2"]) // 取第一个带 ref 的
        #expect(box.value == notes)
        pins.releaseIfSettled(mainRunning: false, tasksInFlight: false, entriesDrained: true)
        #expect(box.value == nil) // 放掉清空
        pins.hold(owner: pins.nextOwner(), pointedCount: 1, refs: ["e2"])
        #expect(box.value == slack) // 换新的一批换新的
        // 与组装根同一接法:ActionTarget 在没有任务目标时经盒子读到所指的应用(running 注假表,不看真机进程)
        let target = ActionTarget(recent: { FrontmostApp(pid: 77, localizedName: "日历") },
                                  running: { $0 == notes.pid ? notes : ($0 == slack.pid ? slack : nil) },
                                  pointed: { box.value })
        #expect(target.resolve().app == slack)
    }
}
