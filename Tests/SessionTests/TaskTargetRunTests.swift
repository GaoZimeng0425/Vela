import Foundation
import Testing
import AgentCore
import ScreenContext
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
        let runner = WorkerAgentRunner(profile: profile, model: ControlledModel([ControlledModel.call(call), ControlledModel.say("好了")]),
                                       tools: probe, sensors: sensor, approvals: TaskCardApprover(), frontmostBundleID: { nil })
        let task = WorkerTask(taskID: "t-\(kind)", kind: kind, instruction: "做事", triggerSeq: 1, rootSeq: 1)
        _ = await runner.run(task, inbox: AgentInbox()) { _ in }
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
        let runner = WorkerAgentRunner(profile: .desktop, model: model, tools: probe, sensors: sensor,
                                       approvals: TaskCardApprover(), frontmostBundleID: { nil })
        _ = await runner.run(WorkerTask(taskID: "t-h1", kind: "desktop", instruction: "做事", triggerSeq: 1, rootSeq: 1),
                             inbox: AgentInbox()) { _ in }
        let memo = TaskTarget.App(pid: 55, name: "备忘录")
        #expect(probe.inner.all == [memo, memo])          // 第二步仍是备忘录,不是 Slack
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
        let runner = WorkerAgentRunner(profile: .desktop, model: model, tools: TargetProbe(), sensors: sensor,
                                       approvals: approvals, frontmostBundleID: { scene.actionTarget.bundleID })
        let run = Task {
            await runner.run(WorkerTask(taskID: "t-term", kind: "desktop", instruction: "回车", triggerSeq: 1, rootSeq: 1),
                             inbox: AgentInbox()) { _ in }
        }
        await firstValue(of: approvals.$pending) { $0.map(\.taskID) == ["t-term"] }  // 弹了确认
        approvals.decide(taskID: "t-term", approved: true)
        _ = await run.value
        #expect(scene.recent == safari)
    }

    @Test("不看屏幕的任务(rewrite):不记目标,工具里读到 nil")
    func rewriteHasNoTarget() async {
        let probe = await run(profile: .rewrite, kind: "rewrite", call: "type_text")
        #expect(probe.all == [nil])
    }
}
