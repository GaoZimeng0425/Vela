import AgentCore
import Foundation
import ScreenContext
import Testing
import TestWaits
@testable import Session

/// 这件任务的目标(TaskTarget)走真实装配链路:WorkerAgentRunner 包运行 → AgentLoop 观察 → ScreenSensor 记下快照的进程 →
/// 执行器链 → 工具里读得到;不看屏幕的 profile 不包。
@MainActor
@Suite("TaskTarget 运行链路", .timeLimit(.minutes(1)))
struct TaskTargetRunTests {
    /// 工具执行时读到的任务目标(nil 也记)
    final class TargetProbe: ToolExecuting, @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [TaskTarget.App?] = []
        var specs: [ToolSpec] { [ToolSpec(name: "click", description: "", parameters: []),
                                 ToolSpec(name: "type_text", description: "", parameters: []),
                                 ToolSpec(name: "press_key", description: "", parameters: [])] }
        func execute(_ call: ToolCall) async throws -> ToolResult {
            let app = TaskTarget.current?.app
            lock.withLock { seen.append(app) }
            return .success("\(call.name) 完成")
        }

        var all: [TaskTarget.App?] { lock.withLock { seen } }
    }

    private func run(profile: AgentProfile, kind: String, call: String) async -> TargetProbe {
        let probe = TargetProbe()
        let sensor = ScreenSensor(snapshot: { AXSnapshot(appName: "备忘录", pid: 55) })
        let model = ControlledModel([ControlledModel.call(call), ControlledModel.say("好了")])
        let runner = WorkerAgentRunner(profile: profile, occupancy: ScreenOccupancy(), model: model,
                                       tools: probe, sensors: sensor, approvals: TaskCardApprover(),
                                       permissions: PermissionState(), frontmostBundleID: { nil }, landing: { $0 })
        let task = WorkerTask(taskID: "t-\(kind)", kind: kind, instruction: "做事", triggerSeq: 1, rootSeq: 1)
        _ = await runner.run(task) { _ in }
        return probe
    }

    @Test("看屏幕的任务:观察记下的应用,工具执行时读得到;运行结束后不留在外面")
    func observedTargetReachesTools() async {
        let probe = await run(profile: .desktop, kind: "desktop", call: "click")
        #expect(probe.all == [TaskTarget.App(pid: 55, name: "备忘录")])
        #expect(TaskTarget.current == nil)
    }

    /// 场景:Vela 以外最近在前台的应用(用户中途会切走);观察与门控都经同一个 ActionTarget 解析
    final class Scene: @unchecked Sendable {
        private let lock = NSLock()
        private var front: FrontmostApp
        private let apps: [pid_t: FrontmostApp]
        init(front: FrontmostApp, others: [FrontmostApp]) {
            self.front = front
            self.apps = Dictionary(uniqueKeysWithValues: ([front] + others).map { ($0.pid, $0) })
        }

        func userSwitches(to pid: pid_t) { lock.withLock { front = apps[pid]! } }
        var recent: FrontmostApp { lock.withLock { front } }
        var actionTarget: ActionTarget { ActionTarget(recent: { self.recent }, running: { self.apps[$0] }) }
        /// 与真快照器同一种看法:按动作目标看
        func snapshot() -> AXSnapshot {
            let app = actionTarget.resolve().app
            return AXSnapshot(appName: app?.localizedName ?? "(未知)", bundleID: app?.bundleID ?? "", pid: app?.pid)
        }
    }

    /// 第一步工具执行时:用户切去了 Slack
    final class SwitchingProbe: ToolExecuting, @unchecked Sendable {
        let scene: Scene
        let inner = TargetProbe()
        init(scene: Scene) { self.scene = scene }
        var specs: [ToolSpec] { inner.specs }
        func execute(_ call: ToolCall) async throws -> ToolResult {
            let result = try await inner.execute(call)
            scene.userSwitches(to: 66)
            return result
        }
    }

    @Test("有目标后用户切去 Slack:观察仍看目标、目标不变,工具读到的仍是它")
    func userSwitchKeepsObservingTarget() async {
        let scene = Scene(front: FrontmostApp(pid: 55, localizedName: "备忘录"), others: [FrontmostApp(pid: 66, localizedName: "Slack")])
        let probe = SwitchingProbe(scene: scene)
        let sensor = ScreenSensor(snapshot: { scene.snapshot() })
        let model = ControlledModel([ControlledModel.call("click"), ControlledModel.call("click"), ControlledModel.say("好了")])
        let runner = WorkerAgentRunner(profile: .desktop, occupancy: ScreenOccupancy(), model: model, tools: probe, sensors: sensor,
                                       approvals: TaskCardApprover(), permissions: PermissionState(), frontmostBundleID: { nil }, landing: { $0 })
        _ = await runner.run(WorkerTask(taskID: "t-h1", kind: "desktop", instruction: "做事", triggerSeq: 1, rootSeq: 1)) { _ in }
        let memo = TaskTarget.App(pid: 55, name: "备忘录")
        #expect(probe.inner.all == [memo, memo]) // 第二步仍是备忘录,不是 Slack
        let observed = model.requests.compactMap { request in
            request.items.compactMap { item -> String? in if case .observation(let o) = item { o.text } else { nil } }.last
        }
        #expect(observed.count >= 2)
        #expect(observed.allSatisfy { $0.contains("备忘录") && !$0.contains("Slack") })
    }

    @Test("目标是终端、最近在前台的换成 Safari(对话窗口在前):press_key enter 照样弹确认")
    func gateJudgesByTaskTarget() async {
        let terminal = FrontmostApp(pid: 70, localizedName: "终端", bundleID: "com.apple.Terminal")
        let safari = FrontmostApp(pid: 80, localizedName: "Safari", bundleID: "com.apple.Safari")
        let scene = Scene(front: terminal, others: [safari])
        // 第一次观察记下终端为目标,之后用户点了 Safari(Vela 以外最近在前台的变成它)
        let sensor = ScreenSensor(snapshot: {
            let snap = scene.snapshot()
            scene.userSwitches(to: 80)
            return snap
        })
        let approvals = TaskCardApprover()
        let model = ControlledModel([ControlledModel.call("press_key", ["key": "enter"], id: "k1"), ControlledModel.say("好了")])
        let runner = WorkerAgentRunner(profile: .desktop, occupancy: ScreenOccupancy(), model: model, tools: TargetProbe(), sensors: sensor,
                                       approvals: approvals, permissions: PermissionState(), frontmostBundleID: { scene.actionTarget.bundleID },
                                       landing: { $0 })
        let run = Task {
            await runner.run(WorkerTask(taskID: "t-term", kind: "desktop", instruction: "回车", triggerSeq: 1, rootSeq: 1)) { _ in }
        }
        await TestWaits.first(of: approvals.$pending) { $0.map(\.taskID) == ["t-term"] } // 弹了确认
        answerApproval(approvals, taskID: "t-term", approved: true)
        _ = await TestWaits.finished(run) // 实现退化、运行不收尾时当场报红,而不是挂死
        #expect(scene.recent == safari)
    }

    struct Field: UIElementHandle {
        let ownerPID: pid_t?
        var summary: String { "输入框" }
        var isTextInput: Bool { true }
        func currentFrame() -> CGRect? { CGRect(x: 0, y: 0, width: 10, height: 10) }
        func press() -> PressOutcome { .unsupported }
        func focus() -> Bool { true }
    }

    struct Fields: ElementResolving {
        let table: [String: Field]
        func element(for ref: String) -> (any UIElementHandle)? { table[ref] }
    }

    @Test("经执行器链:目标是备忘录,不带 ref 的换行不确认;带 ref(属主终端)的 type_text \"ls\\n\" 弹终端回车确认")
    func landingThroughExecutorChain() async {
        let notes = FrontmostApp(pid: 55, localizedName: "备忘录", bundleID: "com.apple.Notes")
        let terminal = FrontmostApp(pid: 70, localizedName: "终端", bundleID: "com.apple.Terminal")
        let apps: [pid_t: FrontmostApp] = [55: notes, 70: terminal]
        let actionTarget = ActionTarget(recent: { notes }, running: { apps[$0] })
        let fields = Fields(table: ["e3": Field(ownerPID: 70)])
        let probe = TargetProbe()
        let approvals = TaskCardApprover()
        let model = ControlledModel([
            ControlledModel.call("type_text", ["text": "ls\n"], id: "plain"),
            ControlledModel.call("type_text", ["text": "ls\n", "ref": "e3"], id: "ref"),
            ControlledModel.say("好了"),
        ])
        // 与真机同一种装配:门控按 actionTarget.bundleID 判,落点解析经 landing 包在门控外
        let runner = WorkerAgentRunner(
            profile: .desktop, occupancy: ScreenOccupancy(), model: model, tools: probe,
            sensors: ScreenSensor(snapshot: { AXSnapshot(appName: "备忘录", bundleID: "com.apple.Notes", pid: 55) }),
            approvals: approvals, permissions: PermissionState(), frontmostBundleID: { actionTarget.bundleID },
            landing: { LandingExecutor(inner: $0, target: actionTarget, elements: fields) })
        let run = Task {
            await runner.run(WorkerTask(taskID: "t-land", kind: "desktop", instruction: "跑命令", triggerSeq: 1, rootSeq: 1)) { _ in }
        }
        await TestWaits.first(of: approvals.$pending) { $0.map(\.taskID) == ["t-land"] }
        #expect(probe.all.count == 1) // 第一步(落在备忘录)没问就执行了;第二步落在终端,停在确认上
        #expect(approvals.pending.first?.reason.contains("终端") == true)
        answerApproval(approvals, taskID: "t-land", approved: true)
        _ = await TestWaits.finished(run) // 实现退化、运行不收尾时当场报红,而不是挂死
        #expect(probe.all.count == 2)
    }

    @Test("不看屏幕的任务(rewrite):不记目标,工具里读到 nil")
    func rewriteHasNoTarget() async {
        let probe = await run(profile: .rewrite, kind: "rewrite", call: "type_text")
        #expect(probe.all == [nil])
    }
}

/// 按任务号找到挂着的请求、按编号答(ADR-0036 第 3.5 节;这件任务没挂着就什么都不做)
@MainActor
private func answerApproval(_ approvals: TaskCardApprover, taskID: String, approved: Bool) {
    guard let card = approvals.pending.first(where: { $0.taskID == taskID }) else { return }
    approvals.answer(requestID: card.requestID, decision: approved ? .allowed : .denied, from: .mac)
}
