import AgentCore
import CoreGraphics
import Foundation
import ScreenContext
import Speaker
import StatusSurface
import Testing
import TestWaits
@testable import Session

/// 主 Agent 自己动手(ADR-0024,2026-12-24):屏幕按需看、第一次动它时占、这一轮结束就放;执行类调用与干活 Agent 走同一条链。
/// 假模型、假工具、数得出采了几次的传感器
@MainActor
@Suite("主 Agent 自己动手", .timeLimit(.minutes(5)))
struct MainAgentDesktopTests {
    final class Panel: StatusPresenting {
        var gateChoices: GateChoices?
        func show(_ phase: SessionPhase) {}
        func showHeard(_ text: String?) {}
    }

    final class CountingSensor: Sensing, @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        var observed: Int { lock.withLock { count } }
        func observe() async -> Observation {
            lock.withLock { count += 1 }
            return Observation(text: "【屏幕观察】测试")
        }
    }

    final class Scripts: BackgroundScripting, @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        var terminated: Int { lock.withLock { count } }
        func start(_ command: String, writeFolders: [String]) async -> String { "job-1" }
        func wait(_ job: String, for timeout: Duration) async -> BackgroundScriptOutcome { .unknown }
        func stop(_ job: String) async -> BackgroundScriptStop { .unknown }
        func terminateAll() async { lock.withLock { count += 1 } }
    }

    /// 记下每次执行时屏幕归谁
    final class Tools: ToolExecuting, @unchecked Sendable {
        let specs: [ToolSpec] = ["click", "type_text", "list_apps", "run_script", "dispatch_task"]
            .map { ToolSpec(name: $0, description: $0, parameters: []) }
        private let lock = NSLock()
        private var ran: [String] = []
        private var holders: [String?] = []
        var occupancy: ScreenOccupancy?
        var executed: [String] { lock.withLock { ran } }
        var holdersSeen: [String?] { lock.withLock { holders } }

        func execute(_ call: ToolCall) async throws -> ToolResult {
            let holder = await occupancy?.holder?.id
            lock.withLock {
                ran.append(call.name)
                holders.append(holder)
            }
            return .success("\(call.name) 完成")
        }
    }

    private struct Rig {
        let main: MainAgentRunner
        let tools: Tools
        let sensor: CountingSensor
        let occupancy: ScreenOccupancy
        let scripts: Scripts
        let approvals: TaskCardApprover
    }

    private func rig(_ model: any LanguageModel, permissions: PermissionState? = nil,
                     profile: AgentProfile = .main, context: ContextState? = nil, sensors: (any Sensing)? = nil,
                     occupancy: ScreenOccupancy = ScreenOccupancy(),
                     driving: Set<String> = ["click", "type_text"]) -> Rig {
        let tools = Tools()
        let sensor = CountingSensor()
        tools.occupancy = occupancy
        let scripts = Scripts()
        let approvals = TaskCardApprover()
        let main = MainAgentRunner(
            profile: profile, model: model, tools: tools, status: Panel(), sessions: AgentSessions(), modelName: "m", feed: ChatFeed(),
            approvals: approvals, permissions: permissions,
            desktop: DesktopAccess(sensors: sensors ?? sensor, context: context,
                                   drivesScreen: { driving.contains($0.name) }, occupancy: occupancy),
            backgroundScripts: { scripts })
        return Rig(main: main, tools: tools, sensor: sensor, occupancy: occupancy, scripts: scripts, approvals: approvals)
    }

    private func typed(_ n: Int) -> MainAgentInput {
        .person(id: "event:\(n)", source: .text, transcript: "第 \(n) 句")
    }

    private func observations(_ request: ModelRequest) -> Int {
        request.items.filter { if case .observation = $0 { true } else { false } }.count
    }

    private func results(_ request: ModelRequest) -> [String] {
        request.items.compactMap { item in
            guard case .toolResult(_, _, let result) = item else { return nil }
            return result.detail
        }
    }

    private func answerApproval(_ approvals: TaskCardApprover, taskID: String, approved: Bool) {
        guard let card = approvals.pending.first(where: { $0.taskID == taskID }) else { return }
        approvals.answer(requestID: card.requestID, decision: approved ? .allowed : .denied, from: .mac)
    }

    private func settle(_ main: MainAgentRunner) async {
        let finished = await TestWaits.value(Task { @MainActor in await main.settle() })
        if finished == nil { main.stop() }
    }

    @Test("闲聊与不动屏幕的轮:不采屏、不占屏幕")
    func chatNeverObserves() async {
        let model = ControlledModel([ControlledModel.call("list_apps"), ControlledModel.say("好")])
        let r = rig(model)
        r.main.receive(typed(1))
        await settle(r.main)
        #expect(r.sensor.observed == 0)
        #expect(model.requests.allSatisfy { observations($0) == 0 })
        #expect(r.tools.holdersSeen == [nil])
    }

    @Test("第一次动屏幕时占上,之后的步才看屏幕;这一轮结束就放,下一轮又从不看开始")
    func observesAfterFirstScreenUse() async {
        let model = ControlledModel([ControlledModel.call("click"), ControlledModel.say("点了"), ControlledModel.say("好")])
        let r = rig(model)
        r.main.receive(typed(1))
        await settle(r.main)
        #expect(observations(model.requests[0]) == 0)
        #expect(observations(model.requests[1]) == 1)
        #expect(r.tools.holdersSeen == ["main"])
        #expect(r.occupancy.holder == nil)
        r.main.receive(typed(2))
        await settle(r.main)
        #expect(r.sensor.observed == 1)
    }

    @Test("看过屏幕的下一轮闲聊:请求里没有上一轮的观察,按日志复原的历史请求也一样")
    func staleObservationDropped() async throws {
        let model = ControlledModel([ControlledModel.call("click"), ControlledModel.say("点了"), ControlledModel.say("好")])
        let r = rig(model)
        r.main.receive(typed(1))
        await settle(r.main)
        r.main.receive(typed(2))
        await settle(r.main)
        #expect(observations(model.requests[2]) == 0)
        let session = try #require(r.main.session)
        let events = session.snapshotEvents()
        let replies = events.filter { if case .assistantMessage = $0.data { true } else { false } }
        let restored = try replies.map { reply in
            try SessionRequestAssembly.items(before: reply.seq, in: session, events: events)
                .filter(\.isObservation).count
        }
        #expect(restored == [0, 1, 0])
    }

    @Test("新一轮没看过屏幕就打字:不执行,下一步带上观察;看过之后同样的调用照做")
    func typingNeedsAKnownTarget() async {
        let type = ControlledModel.call("type_text", ["text": "x"])
        let model = ControlledModel([ControlledModel.call("click", ["x": "1", "y": "2"]), ControlledModel.say("好"),
                                     type, type, ControlledModel.say("打了")])
        let r = rig(model, sensors: ScreenSensor(snapshot: { AXSnapshot(appName: "备忘录", pid: 55) }))
        r.main.receive(typed(1))
        await settle(r.main)
        r.main.receive(typed(2))
        await settle(r.main)
        #expect(r.tools.executed == ["type_text"])
        #expect(observations(model.requests[3]) == 1)
        #expect(results(model.requests[3]).last?.contains("还没看过屏幕") == true)
    }

    @Test("别的任务占着屏幕:这次调用当场失败、说清是谁和能怎么办,工具没执行、也不采屏;不动屏幕的照做")
    func busyScreenFailsFast() async {
        let model = ControlledModel([ControlledModel.call("click", id: "c1"), ControlledModel.call("list_apps", id: "c2"),
                                     ControlledModel.say("好")])
        let r = rig(model)
        _ = r.occupancy.claim(.init(id: "t-1", label: "任务 t-1(desktop:整理桌面)"))
        r.main.receive(typed(1))
        await settle(r.main)
        #expect(r.tools.executed == ["list_apps"])
        #expect(r.sensor.observed == 0)
        let refusal = results(model.requests[1]).first ?? ""
        #expect(refusal.contains("任务 t-1(desktop:整理桌面)") && refusal.contains("dispatch_task") && refusal.contains("等它的结果"))
        #expect(r.occupancy.holder?.id == "t-1") // 别人的占用不归它放
    }

    private final class Flag: @unchecked Sendable {
        private let mutex = NSLock()
        private var value = false
        var isOn: Bool { mutex.withLock { value } }
        func turnOn() { mutex.withLock { value = true } }
    }

    @Test("锁屏:动屏幕的调用不执行、不采屏,并说明派出去等解锁;不动屏幕的照做")
    func lockedScreen() async {
        let model = ControlledModel([ControlledModel.call("click", id: "c1"), ControlledModel.call("list_apps", id: "c2"),
                                     ControlledModel.say("好")])
        let r = rig(model, occupancy: ScreenOccupancy(isLocked: { true }))
        r.main.receive(typed(1))
        await settle(r.main)
        #expect(r.tools.executed == ["list_apps"])
        #expect(r.sensor.observed == 0)
        let refusal = results(model.requests[1]).first ?? ""
        #expect(refusal.contains("屏幕锁着") && refusal.contains("dispatch_task"))
    }

    @Test("放行卡答得晚:点允许时屏幕已经锁了,不执行")
    func lockedWhileApproving() async {
        let flag = Flag()
        // 借一条要放行的命令当「动屏幕」的调用
        let r = rig(gitStatus(), permissions: PermissionState(mode: .standard),
                    occupancy: ScreenOccupancy(isLocked: { flag.isOn }), driving: ["run_script"])
        r.main.receive(typed(1))
        await TestWaits.untilOnMain { !r.approvals.pending.isEmpty }
        flag.turnOn()
        answerApproval(r.approvals, taskID: "main", approved: true)
        await settle(r.main)
        #expect(r.tools.executed.isEmpty)
    }

    @Test("动过屏幕的轮被停掉:屏幕放开,后台命令终止")
    func stopReleases() async {
        let model = ControlledModel([ControlledModel.call("click"), ControlledModel.say("不会到")], holding: [2])
        let r = rig(model)
        r.main.receive(typed(1))
        await model.waitForRequests(2)
        #expect(r.occupancy.holder?.id == "main")
        r.main.stop()
        await settle(r.main)
        #expect(r.occupancy.holder == nil)
        #expect(r.scripts.terminated == 1)
    }

    struct Failing: LanguageModel {
        let inner: ControlledModel
        func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, Error> {
            guard request.items.contains(where: { if case .toolResult = $0 { true } else { false } }) else {
                return inner.stream(request)
            }
            return AsyncThrowingStream { $0.finish(throwing: CocoaError(.fileNoSuchFile)) }
        }
    }

    @Test("动过屏幕的轮出错:屏幕放开")
    func errorReleases() async {
        let r = rig(Failing(inner: ControlledModel([ControlledModel.call("click")])))
        r.main.receive(typed(1))
        await settle(r.main)
        #expect(r.tools.executed == ["click"])
        #expect(r.occupancy.holder == nil)
    }

    private func event(_ n: Int, _ source: ChatFeed.Source = .task) -> MainAgentInput {
        .event(id: "event:\(n)", source: source, title: "事件", body: "好了", speaks: false)
    }

    /// 一轮的开头是谁的:权限档与清单不看它(2026-12-24 用户定)
    enum Opener: CaseIterable {
        case typed, task, webhook, schedule, mixed
    }

    private func open(_ main: MainAgentRunner, _ opener: Opener) {
        switch opener {
        case .typed: main.receive(typed(1))
        case .task: main.receive(event(1, .task))
        case .webhook: main.receive(event(1, .webhook))
        case .schedule: main.receive(event(1, .schedule))
        case .mixed:
            main.receive(event(1, .webhook))
            main.receive(typed(2))
        }
    }

    private func gitStatus() -> ControlledModel {
        ControlledModel([ControlledModel.call("run_script", ["command": "git push"]), ControlledModel.say("好")])
    }

    @Test("标准档:要放行的弹卡、给「始终允许」,拒了这一轮停、工具没执行——哪种来源开的轮都一样", arguments: Opener.allCases)
    func standardAsks(opener: Opener) async {
        let model = gitStatus()
        let r = rig(model, permissions: PermissionState(mode: .standard))
        open(r.main, opener)
        let pending = await TestWaits.untilOnMain { r.approvals.pending.map(\.taskID) == ["main"] }
        #expect(pending)
        #expect(r.approvals.pending.first?.alwaysScope != nil)
        answerApproval(r.approvals, taskID: "main", approved: false)
        await settle(r.main)
        #expect(r.tools.executed.isEmpty)
        #expect(model.requests.count == 1)
    }

    @Test("自动放行档、清单对得上的:不问就做——哪种来源开的轮都一样", arguments: Opener.allCases, [true, false])
    func allowedWithoutAsking(opener: Opener, auto: Bool) async {
        let permissions = auto ? PermissionState(mode: .autoApprove) : PermissionState(alwaysRules: ["script-push"])
        let r = rig(gitStatus(), permissions: permissions)
        open(r.main, opener)
        await settle(r.main)
        #expect(r.approvals.pending.isEmpty)
        #expect(r.tools.executed == ["run_script"])
    }

    @Test("每步都看屏幕的配置:别人占着屏幕时不采屏,也不清共用的状态块")
    func everyStepYieldsToHolder() async {
        let context = ContextState()
        await context.note(target: "别人的应用")
        let profile = AgentProfile(id: "main", summary: "主", systemPrompt: "p", observesScreen: .everyStep,
                                   usesScreen: false)
        let r = rig(ControlledModel([ControlledModel.say("好")]), profile: profile, context: context)
        _ = r.occupancy.claim(.init(id: "t-1", label: "任务 t-1"))
        r.main.receive(typed(1))
        await settle(r.main)
        #expect(r.sensor.observed == 0)
        #expect(await context.render().contains("别人的应用"))
    }

    @Test("占屏被拒的话:派不了活的 Agent 不说等结果,让它收口写明屏幕归谁")
    func busyWithoutDispatch() {
        let text = ScreenClaimingExecutor.busy("click", by: .init(id: "t-1", label: "任务 t-1"), names: ["click"])
        #expect(!text.contains("等它的结果") && !text.contains("dispatch_task"))
        #expect(text.contains("收口") && text.contains("任务 t-1"))
    }

    @Test("只读规划档:点击与跑命令做不了,屏幕也不占;派活这类自己的工具照旧给——哪种来源开的轮都一样", arguments: Opener.allCases)
    func readOnlyBlocksExecution(opener: Opener) async {
        let model = ControlledModel([ControlledModel.call("click"), ControlledModel.say("好")])
        let r = rig(model, permissions: PermissionState(mode: .readOnly))
        open(r.main, opener)
        await settle(r.main)
        #expect(r.tools.executed.isEmpty)
        #expect(r.sensor.observed == 0)
        #expect(model.requests[0].tools.map(\.name) == ["list_apps", "run_script", "dispatch_task"])
        #expect(results(model.requests[1]).first?.contains("只读规划档") == true)
    }

    @Test("开工时屏幕被占、状态块没清的每步看屏 Agent:之后自己第一次占上时补清")
    func everyStepClearsWhenItClaims() async {
        let context = ContextState()
        await context.note(target: "别人的应用")
        let occupancy = ScreenOccupancy()
        _ = occupancy.claim(.init(id: "t-1", label: "任务 t-1"))
        let screen = ScreenSession(holder: .init(id: "main", label: "主 Agent"), occupancy: occupancy,
                                   observation: .everyStep, context: context)
        await screen.begin(claiming: false)
        #expect(await context.render().contains("别人的应用"))
        occupancy.release(id: "t-1")
        _ = await screen.use()
        #expect(await !context.render().contains("别人的应用"))
    }

    @Test("操作电脑的规矩与电脑操作干活 Agent 是同一段;主 Agent 按需看屏、开工不占")
    func sharedRules() {
        // 算用户的话的来源,提示词里一个不落
        for source in [ChatFeed.Source.voice, .text, .phone] {
            #expect(source.isPerson && AgentProfile.main.systemPrompt.contains("「\(source.labelName)」"))
        }
        #expect(AgentProfile.main.systemPrompt.contains(WorkerPrompts.operating))
        #expect(AgentProfile.desktop.systemPrompt.contains(WorkerPrompts.operating))
        #expect(AgentProfile.main.observesScreen == .onDemand && !AgentProfile.main.usesScreen)
        // 指了就要能用(ADR-0051):钉住的 ref 直接用、没有指向可依才要求先看
        #expect(AgentProfile.main.systemPrompt.contains("其中的 [eN] 是用户亲手钉的,就在你的元素表里"))
        #expect(AgentProfile.main.systemPrompt.contains("没有「用户指了」可依、也还没看到屏幕时"))
    }

    // MARK: 带指向的输入叫醒观察(ADR-0051)

    private func pointed(_ n: Int) -> MainAgentInput {
        .person(id: "event:\(n)", source: .text, transcript: "点它", said: PointingMessage.render(transcript: "点它", pointed: [
            PointingInput(tool: .pin, point: CGPoint(x: 1, y: 2),
                          target: PointedElement(ref: "e1", role: "AXButton", label: "删除", appName: "备忘录")),
        ]))
    }

    @Test("带指向的输入:开轮就叫醒观察,第一条请求就带着;不带指向的照旧不采")
    func pointedInputWakesObservation() async {
        let model = ControlledModel([ControlledModel.say("点了"), ControlledModel.say("也点了")])
        let r = rig(model)
        r.main.receive(pointed(1))
        await settle(r.main)
        #expect(r.sensor.observed == 1)
        #expect(observations(model.requests[0]) == 1)
        #expect(r.occupancy.holder == nil) // 叫醒不占屏
        // end() 清掉:下一批带指向的照样再叫醒;不带指向的(闲聊)仍不采
        r.main.receive(pointed(2))
        await settle(r.main)
        #expect(r.sensor.observed == 2)
        r.main.receive(typed(3))
        await settle(r.main)
        #expect(r.sensor.observed == 2)
    }

    @Test("叫醒只对按需观察起作用:不占屏;收尾回假;.never、.everyStep 不受影响")
    func requestObservationWakesOnDemandOnly() async {
        let occupancy = ScreenOccupancy()
        let screen = ScreenSession(holder: .init(id: "main", label: ForegroundEvent.mainAgent), occupancy: occupancy,
                                   observation: .onDemand, context: ContextState())
        let sensor = OnDemandSensor(inner: CountingSensor(), screen: screen)
        #expect(await !sensor.isDue())
        await screen.requestObservation()
        #expect(await sensor.isDue())
        #expect(occupancy.holder == nil) // 没占屏
        screen.end()
        #expect(await !sensor.isDue())

        let never = ScreenSession(holder: .init(id: "main", label: "主"), occupancy: ScreenOccupancy(),
                                  observation: .never, context: nil)
        await never.requestObservation()
        #expect(await !OnDemandSensor(inner: CountingSensor(), screen: never).isDue())

        let everyStep = ScreenSession(holder: .init(id: "main", label: "主"), occupancy: ScreenOccupancy(),
                                      observation: .everyStep, context: nil)
        let everyStepSensor = OnDemandSensor(inner: CountingSensor(), screen: everyStep)
        #expect(await everyStepSensor.isDue())
        await everyStep.requestObservation()
        #expect(await everyStepSensor.isDue()) // 本来就看,不多采也不占
    }

    @Test("别人占着屏时叫醒:不清共用的状态块、不采;空出来才出列,第一次真采之前补清一次(不多清)")
    func requestObservationWaitsForHolder() async {
        let occupancy = ScreenOccupancy()
        let context = ContextState()
        await context.note(target: "干活 Agent 的应用")
        let screen = ScreenSession(holder: .init(id: "main", label: ForegroundEvent.mainAgent), occupancy: occupancy,
                                   observation: .onDemand, context: context)
        let sensor = OnDemandSensor(inner: CountingSensor(), screen: screen)
        _ = occupancy.claim(.init(id: "t-1", label: "任务 t-1"))
        await screen.requestObservation()
        #expect(await !sensor.isDue()) // 别人占着:不采
        #expect(await context.render().contains("干活 Agent 的应用")) // 也不清它正在用的状态块
        occupancy.release(id: "t-1")
        #expect(await sensor.isDue()) // 空出来就出列
        await sensor.observe() // 第一次真采之前把欠的态补清
        #expect(await !context.render().contains("干活 Agent 的应用"))
        await context.note(target: "刚看到的")
        await sensor.observe()
        #expect(await context.render().contains("刚看到的")) // 欠条已放下,不再清
    }

    @Test("叫醒时欠下的态,第一次动屏幕(use)清掉,freshenIfOwed 不再清")
    func useClearsOwedStateOnce() async {
        let occupancy = ScreenOccupancy()
        let context = ContextState()
        await context.note(target: "干活 Agent 的应用")
        let screen = ScreenSession(holder: .init(id: "main", label: ForegroundEvent.mainAgent), occupancy: occupancy,
                                   observation: .onDemand, context: context)
        let sensor = OnDemandSensor(inner: CountingSensor(), screen: screen)
        _ = occupancy.claim(.init(id: "t-1", label: "任务 t-1"))
        await screen.requestObservation()
        occupancy.release(id: "t-1")
        #expect(await sensor.isDue())
        #expect(await screen.use() == nil) // 第一次动屏幕:占上并清态
        #expect(await !context.render().contains("干活 Agent 的应用"))
        await context.note(target: "刚看到的")
        await sensor.observe()
        #expect(await context.render().contains("刚看到的")) // use 已清过,不再清
    }

    @Test("轮中插进带指向的话:下一步请求前就叫醒观察")
    func pointedSteerWakesObservation() async {
        let model = ControlledModel([ControlledModel.call("list_apps"), ControlledModel.say("好了")], holding: [1])
        let r = rig(model)
        r.main.receive(typed(1))
        await model.waitForRequests(1)
        #expect(r.sensor.observed == 0) // 开轮那批不带指向:第一问前没采
        r.main.receive(pointed(2)) // 轮中插队:带指向的人话进插队格
        model.release(1)
        await settle(r.main)
        #expect(r.sensor.observed == 1)
        #expect(observations(model.requests[0]) == 0)
        #expect(observations(model.requests[1]) == 1) // 步边界读到它,下一问就带上观察
    }
}
