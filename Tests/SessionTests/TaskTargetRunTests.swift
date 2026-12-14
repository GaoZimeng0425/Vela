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
                                 ToolSpec(name: "type_text", description: "", parameters: [])] }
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

    /// 场景:谁在前台、对话窗口在不在前(工具执行时切换,模拟用户中途点去别的应用)
    final class Scene: @unchecked Sendable {
        private let lock = NSLock()
        private var front = AXSnapshot(appName: "备忘录", pid: 55)
        private var velaFront = false
        private var targeted: [pid_t] = []
        func userSwitchesToChatThen(_ other: AXSnapshot) { lock.withLock { velaFront = true; front = other } }
        var frontSnapshot: AXSnapshot { lock.withLock { front } }
        var isVelaFront: Bool { lock.withLock { velaFront } }
        func noteTargeted(_ pid: pid_t) { lock.withLock { targeted.append(pid) } }
        var targetedCaptures: [pid_t] { lock.withLock { targeted } }
    }

    /// 第一步工具执行时:对话窗口到了前面,最近在前台的换成 Slack
    final class SwitchingProbe: ToolExecuting, @unchecked Sendable {
        let scene: Scene
        let inner = TargetProbe()
        init(scene: Scene) { self.scene = scene }
        var specs: [ToolSpec] { inner.specs }
        func execute(_ call: ToolCall) async throws -> ToolResult {
            let result = try await inner.execute(call)
            scene.userSwitchesToChatThen(AXSnapshot(appName: "Slack", pid: 66))
            return result
        }
    }

    @Test("对话窗口在前、已有目标:观察直接看目标(不跟着最近前台换成 Slack),目标不变,工具读到的仍是它")
    func chatInFrontKeepsObservingTarget() async {
        let scene = Scene()
        let probe = SwitchingProbe(scene: scene)
        let sensor = ScreenSensor(
            snapshot: { scene.frontSnapshot },
            targetSnapshot: { app in scene.noteTargeted(app.pid); return AXSnapshot(appName: app.name ?? "", pid: app.pid) },
            selfIsFrontmost: { scene.isVelaFront })
        let model = ControlledModel([ControlledModel.call("click"), ControlledModel.call("click"), ControlledModel.say("好了")])
        let runner = WorkerAgentRunner(profile: .desktop, model: model, tools: probe, sensors: sensor,
                                       approvals: TaskCardApprover(), frontmostBundleID: { nil })
        _ = await runner.run(WorkerTask(taskID: "t-h1", kind: "desktop", instruction: "做事", triggerSeq: 1, rootSeq: 1),
                             inbox: AgentInbox()) { _ in }
        let memo = TaskTarget.App(pid: 55, name: "备忘录")
        #expect(probe.inner.all == [memo, memo])          // 第二步仍是备忘录,不是 Slack
        #expect(!scene.targetedCaptures.isEmpty && scene.targetedCaptures.allSatisfy { $0 == 55 })  // 之后的观察看的是目标
        let observed = model.requests.dropFirst().compactMap { request in
            request.items.compactMap { item -> String? in if case .observation(let o) = item { o.text } else { nil } }.last
        }
        #expect(observed.allSatisfy { !$0.contains("Slack") })
    }

    @Test("不看屏幕的任务(rewrite):不记目标,工具里读到 nil")
    func rewriteHasNoTarget() async {
        let probe = await run(profile: .rewrite, kind: "rewrite", call: "type_text")
        #expect(probe.all == [nil])
    }
}
