import Combine
import Foundation
import Testing
import AgentCore
import StatusSurface
@testable import Session

/// 放行挂任务卡(ADR-0024 4.2 第 6 条):多件各等各的;恰好一件在等时浮窗也出按钮。
/// 「始终允许」(ADR-0025):说得清范围的规则多一个按钮,回答三态。
@MainActor
@Suite("TaskCardApprover", .timeLimit(.minutes(1)))
struct TaskCardApproverTests {
    final class Panel: StatusPresenting, ObservableObject {
        var onGateDecision: (@MainActor (Bool) -> Void)?
        var onGateAlways: GateAlwaysOption?
        @Published var shown: [SessionPhase] = []
        func show(_ phase: SessionPhase) { shown.append(phase) }
    }

    /// 说得清范围的一条规则
    private static let always = AlwaysRule(key: "run-script:git status", scope: "命令头「git status」")

    @Test("两件同时等:各自的卡各自放行,互不影响")
    func independentTasks() async {
        let center = TaskCardApprover()
        let a = Task { await center.approver(for: "a").approve(reason: "执行命令?ls", alwaysRule: nil) }
        let b = Task { await center.approver(for: "b").approve(reason: "退出「备忘录」?", alwaysRule: nil) }
        await firstValue(of: center.$pending) { $0.count == 2 }
        center.decide(taskID: "b", approved: false)
        center.decide(taskID: "a", approved: true)
        #expect(await a.value == .allowed)
        #expect(await b.value == .denied)
        #expect(center.pending.isEmpty)
    }

    @Test("等过时限按拒绝;记下是超时(取走即清),手动拒绝的不算")
    func timesOut() async {
        let center = TaskCardApprover(timeout: .milliseconds(20))
        #expect(await center.approver(for: "a").approve(reason: "r", alwaysRule: nil) == .denied)
        #expect(center.pending.isEmpty)
        #expect(center.takeTimedOut(taskID: "a"))
        #expect(!center.takeTimedOut(taskID: "a"))
        let manual = TaskCardApprover()
        let b = Task { await manual.approver(for: "b").approve(reason: "r", alwaysRule: nil) }
        await firstValue(of: manual.$pending) { $0.count == 1 }
        manual.decide(taskID: "b", approved: false)
        #expect(await b.value == .denied)
        #expect(!manual.takeTimedOut(taskID: "b"))
        #expect(TaskCardApprover().timeoutDescription == "30 分钟")
    }

    @Test("两件在等,放行 A 后浮窗显示 B 并带按钮(不被「已放行」盖掉)")
    func approvingOneKeepsOther() async {
        let panel = Panel()
        let center = TaskCardApprover(status: panel)
        let a = Task { await center.approver(for: "a").approve(reason: "ra", alwaysRule: nil) }
        await firstValue(of: center.$pending) { $0.count == 1 }
        let b = Task { await center.approver(for: "b").approve(reason: "rb", alwaysRule: nil) }
        await firstValue(of: center.$pending) { $0.count == 2 }
        center.decide(taskID: "a", approved: true)
        #expect(await a.value == .allowed)
        #expect(panel.shown.last == .executing(label: "rb", awaitingApproval: true))
        panel.onGateDecision?(true)
        #expect(await b.value == .allowed)
        // 先显示「已放行」,再交回空闲(浮窗淡出,不会一直挂着这句)
        #expect(panel.shown.suffix(2) == [.executing(label: "已放行,执行中…", awaitingApproval: false), .idle])
    }

    @Test("在等的归 0(拒绝 / 超时 / 停止):收起浮窗上的放行按钮")
    func panelCollapsesWhenNoneLeft() async {
        let panel = Panel()
        let center = TaskCardApprover(timeout: .milliseconds(20), status: panel)
        #expect(await center.approver(for: "a").approve(reason: "r", alwaysRule: Self.always) == .denied)
        #expect(panel.onGateDecision == nil)
        #expect(panel.onGateAlways == nil)
        #expect(panel.shown.last == .idle)
        let stopped = Panel()
        let other = TaskCardApprover(status: stopped)
        let waiting = Task { await other.approver(for: "b").approve(reason: "r", alwaysRule: Self.always) }
        await firstValue(of: other.$pending) { $0.count == 1 }
        waiting.cancel()
        #expect(await waiting.value == .denied)
        await firstValue(of: stopped.$shown) { $0.last == .idle }
        #expect(stopped.onGateDecision == nil)
        #expect(stopped.onGateAlways == nil)
    }

    @Test("运行被停止:在等的放行立即以拒绝返回")
    func cancelled() async {
        let center = TaskCardApprover()
        let waiting = Task { await center.approver(for: "a").approve(reason: "r", alwaysRule: nil) }
        await firstValue(of: center.$pending) { $0.count == 1 }
        waiting.cancel()
        #expect(await waiting.value == .denied)
        await firstValue(of: center.$pending) { $0.isEmpty }
    }

    @Test("恰好一件在等:浮窗出按钮,点了就是这一件;两件时浮窗只提示去卡上")
    func panelButtons() async {
        let panel = Panel()
        let center = TaskCardApprover(status: panel)
        let a = Task { await center.approver(for: "a").approve(reason: "执行命令?ls", alwaysRule: nil) }
        await firstValue(of: center.$pending) { $0.count == 1 }
        #expect(panel.shown.last == .executing(label: "执行命令?ls", awaitingApproval: true))
        let b = Task { await center.approver(for: "b").approve(reason: "r2", alwaysRule: Self.always) }
        await firstValue(of: center.$pending) { $0.count == 2 }
        #expect(panel.onGateDecision == nil)
        center.decide(taskID: "b", approved: false)
        #expect(await b.value == .denied)
        panel.onGateDecision?(true)  // 只剩 a:浮窗按钮放的是 a
        #expect(await a.value == .allowed)
        #expect(panel.onGateDecision == nil)
    }

    // MARK: - 始终允许(ADR-0025)

    @Test("浮窗上点「始终允许»:按放行处理、回答带「始终」;卡上与浮窗上都带着范围说明;浮窗先显示「已始终允许」")
    func alwaysFromPanel() async {
        let panel = Panel()
        let center = TaskCardApprover(status: panel)
        let a = Task { await center.approver(for: "a").approve(reason: "执行命令?\ngit status -s", alwaysRule: Self.always) }
        await firstValue(of: center.$pending) { $0.count == 1 }
        #expect(center.pending.first?.alwaysScope == "命令头「git status」")
        // 浮窗上显示的是整条命令;交给它的范围说明说的是记住的那一条
        #expect(panel.onGateAlways?.scope == "命令头「git status」")
        panel.onGateAlways?.choose()
        #expect(await a.value == .always)
        #expect(center.pending.isEmpty)
        #expect(panel.onGateAlways == nil)
        #expect(panel.shown.suffix(2) == [.executing(label: "已始终允许,执行中…", awaitingApproval: false), .idle])
    }

    @Test("任务卡上点「始终允许」")
    func alwaysFromCard() async {
        let center = TaskCardApprover()
        let b = Task { await center.approver(for: "b").approve(reason: "r", alwaysRule: Self.always) }
        await firstValue(of: center.$pending) { $0.count == 1 }
        center.alwaysAllow(taskID: "b")
        #expect(await b.value == .always)
    }

    @Test("说不清范围的规则:卡上没有范围说明、浮窗也没有「始终允许」回调;没在等的任务点了不算数")
    func noAlwaysOption() async {
        let panel = Panel()
        let center = TaskCardApprover(status: panel)
        let a = Task { await center.approver(for: "a").approve(reason: "执行命令?\ngit status; rm -rf ~", alwaysRule: nil) }
        await firstValue(of: center.$pending) { $0.count == 1 }
        #expect(center.pending.first?.alwaysScope == nil)
        #expect(panel.onGateAlways == nil)
        center.alwaysAllow(taskID: "没在等的")  // 什么都不做
        #expect(center.pending.count == 1)
        center.decide(taskID: "a", approved: true)
        #expect(await a.value == .allowed)
    }

    @Test("浮窗的「始终允许」跟着当前显示的那一件走:换成不能始终允许的那件就收起")
    func panelAlwaysFollowsTheOneShown() async {
        let panel = Panel()
        let center = TaskCardApprover(status: panel)
        let compound = Task { await center.approver(for: "compound").approve(reason: "rc", alwaysRule: nil) }
        await firstValue(of: center.$pending) { $0.count == 1 }
        #expect(panel.onGateAlways == nil)
        let listed = Task { await center.approver(for: "listed").approve(reason: "rl", alwaysRule: Self.always) }
        await firstValue(of: center.$pending) { $0.count == 2 }
        #expect(panel.onGateAlways == nil)  // 两件在等:浮窗只提示去卡上
        center.decide(taskID: "compound", approved: false)
        #expect(await compound.value == .denied)
        #expect(panel.onGateAlways != nil)  // 只剩能始终允许的那件
        panel.onGateAlways?.choose()
        #expect(await listed.value == .always)
        // 反过来:剩下的是不能始终允许的那件,按钮收起
        let plain = Task { await center.approver(for: "plain").approve(reason: "rp", alwaysRule: nil) }
        let other = Task { await center.approver(for: "other").approve(reason: "ro", alwaysRule: Self.always) }
        await firstValue(of: center.$pending) { $0.count == 2 }
        center.decide(taskID: "other", approved: true)
        #expect(await other.value == .allowed)
        #expect(panel.onGateAlways == nil)
        panel.onGateDecision?(true)
        #expect(await plain.value == .allowed)
    }
}
