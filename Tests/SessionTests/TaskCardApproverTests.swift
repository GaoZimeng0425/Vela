import Foundation
import Testing
import AgentCore
import StatusSurface
@testable import Session

/// 放行挂任务卡(ADR-0024 4.2 第 6 条):多件各等各的;恰好一件在等时浮窗也出按钮。
@MainActor
@Suite("TaskCardApprover")
struct TaskCardApproverTests {
    final class Panel: StatusPresenting {
        var onGateDecision: (@MainActor (Bool) -> Void)?
        var shown: [SessionPhase] = []
        func show(_ phase: SessionPhase) { shown.append(phase) }
    }

    @Test("两件同时等:各自的卡各自放行,互不影响")
    func independentTasks() async {
        let center = TaskCardApprover()
        let a = Task { await center.approver(for: "a").approve(reason: "执行命令?ls") }
        let b = Task { await center.approver(for: "b").approve(reason: "退出「备忘录」?") }
        #expect(await waitUntil { center.pending.count == 2 })
        center.decide(taskID: "b", approved: false)
        center.decide(taskID: "a", approved: true)
        #expect(await a.value == true)
        #expect(await b.value == false)
        #expect(center.pending.isEmpty)
    }

    @Test("等过时限按拒绝")
    func timesOut() async {
        let center = TaskCardApprover(timeout: .milliseconds(20))
        #expect(await center.approver(for: "a").approve(reason: "r") == false)
        #expect(center.pending.isEmpty)
    }

    @Test("运行被停止:在等的放行立即以拒绝返回")
    func cancelled() async {
        let center = TaskCardApprover()
        let waiting = Task { await center.approver(for: "a").approve(reason: "r") }
        #expect(await waitUntil { center.pending.count == 1 })
        waiting.cancel()
        #expect(await waiting.value == false)
        #expect(await waitUntil { center.pending.isEmpty })
    }

    @Test("恰好一件在等:浮窗出按钮,点了就是这一件;两件时浮窗只提示去卡上")
    func panelButtons() async {
        let panel = Panel()
        let center = TaskCardApprover(status: panel)
        let a = Task { await center.approver(for: "a").approve(reason: "执行命令?ls") }
        #expect(await waitUntil { center.pending.count == 1 })
        #expect(panel.shown.last == .executing(label: "执行命令?ls", awaitingApproval: true))
        let b = Task { await center.approver(for: "b").approve(reason: "r2") }
        #expect(await waitUntil { center.pending.count == 2 })
        #expect(panel.onGateDecision == nil)
        center.decide(taskID: "b", approved: false)
        _ = await b.value
        panel.onGateDecision?(true)  // 只剩 a:浮窗按钮放的是 a
        #expect(await a.value == true)
        #expect(panel.onGateDecision == nil)
    }
}
