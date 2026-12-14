import Combine
import Foundation
import Testing
import AgentCore
import StatusSurface
@testable import Session

/// 放行挂任务卡(ADR-0024 4.2 第 6 条):多件各等各的;恰好一件在等时浮窗也出按钮。
@MainActor
@Suite("TaskCardApprover", .timeLimit(.minutes(1)))
struct TaskCardApproverTests {
    final class Panel: StatusPresenting, ObservableObject {
        var onGateDecision: (@MainActor (Bool) -> Void)?
        @Published var shown: [SessionPhase] = []
        func show(_ phase: SessionPhase) { shown.append(phase) }
    }

    @Test("两件同时等:各自的卡各自放行,互不影响")
    func independentTasks() async {
        let center = TaskCardApprover()
        let a = Task { await center.approver(for: "a").approve(reason: "执行命令?ls") }
        let b = Task { await center.approver(for: "b").approve(reason: "退出「备忘录」?") }
        await firstValue(of: center.$pending) { $0.count == 2 }
        center.decide(taskID: "b", approved: false)
        center.decide(taskID: "a", approved: true)
        #expect(await a.value == true)
        #expect(await b.value == false)
        #expect(center.pending.isEmpty)
    }

    @Test("等过时限按拒绝;记下是超时(取走即清),手动拒绝的不算")
    func timesOut() async {
        let center = TaskCardApprover(timeout: .milliseconds(20))
        #expect(await center.approver(for: "a").approve(reason: "r") == false)
        #expect(center.pending.isEmpty)
        #expect(center.takeTimedOut(taskID: "a"))
        #expect(!center.takeTimedOut(taskID: "a"))
        let manual = TaskCardApprover()
        let b = Task { await manual.approver(for: "b").approve(reason: "r") }
        await firstValue(of: manual.$pending) { $0.count == 1 }
        manual.decide(taskID: "b", approved: false)
        _ = await b.value
        #expect(!manual.takeTimedOut(taskID: "b"))
        #expect(TaskCardApprover().timeoutDescription == "30 分钟")
    }

    @Test("两件在等,放行 A 后浮窗显示 B 并带按钮(不被「已放行」盖掉)")
    func approvingOneKeepsOther() async {
        let panel = Panel()
        let center = TaskCardApprover(status: panel)
        let a = Task { await center.approver(for: "a").approve(reason: "ra") }
        await firstValue(of: center.$pending) { $0.count == 1 }
        let b = Task { await center.approver(for: "b").approve(reason: "rb") }
        await firstValue(of: center.$pending) { $0.count == 2 }
        center.decide(taskID: "a", approved: true)
        #expect(await a.value == true)
        #expect(panel.shown.last == .executing(label: "rb", awaitingApproval: true))
        panel.onGateDecision?(true)
        #expect(await b.value == true)
        // 先显示「已放行」,再交回空闲(浮窗淡出,不会一直挂着这句)
        #expect(panel.shown.suffix(2) == [.executing(label: "已放行,执行中…", awaitingApproval: false), .idle])
    }

    @Test("在等的归 0(拒绝 / 超时 / 停止):收起浮窗上的放行按钮")
    func panelCollapsesWhenNoneLeft() async {
        let panel = Panel()
        let center = TaskCardApprover(timeout: .milliseconds(20), status: panel)
        #expect(await center.approver(for: "a").approve(reason: "r") == false)
        #expect(panel.onGateDecision == nil)
        #expect(panel.shown.last == .idle)
        let stopped = Panel()
        let other = TaskCardApprover(status: stopped)
        let waiting = Task { await other.approver(for: "b").approve(reason: "r") }
        await firstValue(of: other.$pending) { $0.count == 1 }
        waiting.cancel()
        _ = await waiting.value
        await firstValue(of: stopped.$shown) { $0.last == .idle }
        #expect(stopped.onGateDecision == nil)
    }

    @Test("运行被停止:在等的放行立即以拒绝返回")
    func cancelled() async {
        let center = TaskCardApprover()
        let waiting = Task { await center.approver(for: "a").approve(reason: "r") }
        await firstValue(of: center.$pending) { $0.count == 1 }
        waiting.cancel()
        #expect(await waiting.value == false)
        await firstValue(of: center.$pending) { $0.isEmpty }
    }

    @Test("恰好一件在等:浮窗出按钮,点了就是这一件;两件时浮窗只提示去卡上")
    func panelButtons() async {
        let panel = Panel()
        let center = TaskCardApprover(status: panel)
        let a = Task { await center.approver(for: "a").approve(reason: "执行命令?ls") }
        await firstValue(of: center.$pending) { $0.count == 1 }
        #expect(panel.shown.last == .executing(label: "执行命令?ls", awaitingApproval: true))
        let b = Task { await center.approver(for: "b").approve(reason: "r2") }
        await firstValue(of: center.$pending) { $0.count == 2 }
        #expect(panel.onGateDecision == nil)
        center.decide(taskID: "b", approved: false)
        _ = await b.value
        panel.onGateDecision?(true)  // 只剩 a:浮窗按钮放的是 a
        #expect(await a.value == true)
        #expect(panel.onGateDecision == nil)
    }
}
