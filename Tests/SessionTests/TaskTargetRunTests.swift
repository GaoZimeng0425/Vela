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

    @Test("不看屏幕的任务(rewrite):不记目标,工具里读到 nil")
    func rewriteHasNoTarget() async {
        let probe = await run(profile: .rewrite, kind: "rewrite", call: "type_text")
        #expect(probe.all == [nil])
    }
}
