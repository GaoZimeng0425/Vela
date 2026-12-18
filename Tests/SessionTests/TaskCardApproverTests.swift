import Combine
import Foundation
import Testing
import AgentCore
import StatusSurface
@testable import Session
import TestWaits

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
        await TestWaits.first(of: center.$pending) { $0.count == 2 }
        center.decide(taskID: "b", approved: false)
        center.decide(taskID: "a", approved: true)
        #expect(await TestWaits.value(a) == .allowed)
        #expect(await TestWaits.value(b) == .denied)
        #expect(center.pending.isEmpty)
    }

    @Test("等过时限按拒绝;记下是超时(取走即清),手动拒绝的不算")
    func timesOut() async {
        let center = TaskCardApprover(timeout: .milliseconds(20))
        let a = Task { await center.approver(for: "a").approve(reason: "r", alwaysRule: nil) }
        #expect(await TestWaits.value(a) == .denied)
        #expect(center.pending.isEmpty)
        #expect(center.takeTimedOut(taskID: "a"))
        #expect(!center.takeTimedOut(taskID: "a"))
        let manual = TaskCardApprover()
        let b = Task { await manual.approver(for: "b").approve(reason: "r", alwaysRule: nil) }
        await TestWaits.first(of: manual.$pending) { $0.count == 1 }
        manual.decide(taskID: "b", approved: false)
        #expect(await TestWaits.value(b) == .denied)
        #expect(!manual.takeTimedOut(taskID: "b"))
        #expect(TaskCardApprover().timeoutDescription == "30 分钟")
    }

    @Test("两件在等,放行 A 后浮窗显示 B 并带按钮(不被「已放行」盖掉)")
    func approvingOneKeepsOther() async {
        let panel = Panel()
        let center = TaskCardApprover(status: panel)
        let a = Task { await center.approver(for: "a").approve(reason: "ra", alwaysRule: nil) }
        await TestWaits.first(of: center.$pending) { $0.count == 1 }
        let b = Task { await center.approver(for: "b").approve(reason: "rb", alwaysRule: nil) }
        await TestWaits.first(of: center.$pending) { $0.count == 2 }
        center.decide(taskID: "a", approved: true)
        #expect(await TestWaits.value(a) == .allowed)
        #expect(panel.shown.last == .executing(label: "rb", awaitingApproval: true))
        panel.onGateDecision?(true)
        #expect(await TestWaits.value(b) == .allowed)
        // 先显示「已放行」,再交回空闲(浮窗淡出,不会一直挂着这句)
        #expect(panel.shown.suffix(2) == [.executing(label: "已放行,执行中…", awaitingApproval: false), .idle])
    }

    @Test("在等的归 0(拒绝 / 超时 / 停止):收起浮窗上的放行按钮")
    func panelCollapsesWhenNoneLeft() async {
        let panel = Panel()
        let center = TaskCardApprover(timeout: .milliseconds(20), status: panel)
        let a = Task { await center.approver(for: "a").approve(reason: "r", alwaysRule: Self.always) }
        #expect(await TestWaits.value(a) == .denied)
        #expect(panel.onGateDecision == nil)
        #expect(panel.onGateAlways == nil)
        #expect(panel.shown.last == .idle)
        let stopped = Panel()
        let other = TaskCardApprover(status: stopped)
        let waiting = Task { await other.approver(for: "b").approve(reason: "r", alwaysRule: Self.always) }
        await TestWaits.first(of: other.$pending) { $0.count == 1 }
        waiting.cancel()
        #expect(await TestWaits.value(waiting) == .denied)
        await TestWaits.first(of: stopped.$shown) { $0.last == .idle }
        #expect(stopped.onGateDecision == nil)
        #expect(stopped.onGateAlways == nil)
    }

    @Test("运行被停止:在等的放行立即以拒绝返回")
    func cancelled() async {
        let center = TaskCardApprover()
        let waiting = Task { await center.approver(for: "a").approve(reason: "r", alwaysRule: nil) }
        await TestWaits.first(of: center.$pending) { $0.count == 1 }
        waiting.cancel()
        #expect(await TestWaits.value(waiting) == .denied)
        await TestWaits.first(of: center.$pending) { $0.isEmpty }
    }

    @Test("恰好一件在等:浮窗出按钮,点了就是这一件;两件时浮窗只提示去卡上")
    func panelButtons() async {
        let panel = Panel()
        let center = TaskCardApprover(status: panel)
        let a = Task { await center.approver(for: "a").approve(reason: "执行命令?ls", alwaysRule: nil) }
        await TestWaits.first(of: center.$pending) { $0.count == 1 }
        #expect(panel.shown.last == .executing(label: "执行命令?ls", awaitingApproval: true))
        let b = Task { await center.approver(for: "b").approve(reason: "r2", alwaysRule: Self.always) }
        await TestWaits.first(of: center.$pending) { $0.count == 2 }
        #expect(panel.onGateDecision == nil)
        center.decide(taskID: "b", approved: false)
        #expect(await TestWaits.value(b) == .denied)
        panel.onGateDecision?(true)  // 只剩 a:浮窗按钮放的是 a
        #expect(await TestWaits.value(a) == .allowed)
        #expect(panel.onGateDecision == nil)
    }

    // MARK: - 始终允许(ADR-0025)

    @Test("浮窗上点「始终允许»:按放行处理、回答带「始终」;卡上与浮窗上都带着范围说明;浮窗先显示「已始终允许」")
    func alwaysFromPanel() async {
        let panel = Panel()
        let center = TaskCardApprover(status: panel)
        let a = Task { await center.approver(for: "a").approve(reason: "执行命令?\ngit status -s", alwaysRule: Self.always) }
        await TestWaits.first(of: center.$pending) { $0.count == 1 }
        #expect(center.pending.first?.alwaysScope == "命令头「git status」")
        // 浮窗上显示的是整条命令;交给它的范围说明说的是记住的那一条
        #expect(panel.onGateAlways?.scope == "命令头「git status」")
        panel.onGateAlways?.choose()
        #expect(await TestWaits.value(a) == .always)
        #expect(center.pending.isEmpty)
        #expect(panel.onGateAlways == nil)
        #expect(panel.shown.suffix(2) == [.executing(label: "已始终允许,执行中…", awaitingApproval: false), .idle])
    }

    @Test("任务卡上点「始终允许」")
    func alwaysFromCard() async {
        let center = TaskCardApprover()
        let b = Task { await center.approver(for: "b").approve(reason: "r", alwaysRule: Self.always) }
        await TestWaits.first(of: center.$pending) { $0.count == 1 }
        center.alwaysAllow(taskID: "b")
        #expect(await TestWaits.value(b) == .always)
    }

    @Test("说不清范围的规则:卡上没有范围说明、浮窗也没有「始终允许」回调;没在等的任务点了不算数")
    func noAlwaysOption() async {
        let panel = Panel()
        let center = TaskCardApprover(status: panel)
        let a = Task { await center.approver(for: "a").approve(reason: "执行命令?\ngit status; rm -rf ~", alwaysRule: nil) }
        await TestWaits.first(of: center.$pending) { $0.count == 1 }
        #expect(center.pending.first?.alwaysScope == nil)
        #expect(panel.onGateAlways == nil)
        center.alwaysAllow(taskID: "没在等的")  // 什么都不做
        #expect(center.pending.count == 1)
        center.decide(taskID: "a", approved: true)
        #expect(await TestWaits.value(a) == .allowed)
    }

    @Test("浮窗的「始终允许」跟着当前显示的那一件走:换成不能始终允许的那件就收起")
    func panelAlwaysFollowsTheOneShown() async {
        let panel = Panel()
        let center = TaskCardApprover(status: panel)
        let compound = Task { await center.approver(for: "compound").approve(reason: "rc", alwaysRule: nil) }
        await TestWaits.first(of: center.$pending) { $0.count == 1 }
        #expect(panel.onGateAlways == nil)
        let listed = Task { await center.approver(for: "listed").approve(reason: "rl", alwaysRule: Self.always) }
        await TestWaits.first(of: center.$pending) { $0.count == 2 }
        #expect(panel.onGateAlways == nil)  // 两件在等:浮窗只提示去卡上
        center.decide(taskID: "compound", approved: false)
        #expect(await TestWaits.value(compound) == .denied)
        #expect(panel.onGateAlways != nil)  // 只剩能始终允许的那件
        panel.onGateAlways?.choose()
        #expect(await TestWaits.value(listed) == .always)
        // 反过来:剩下的是不能始终允许的那件,按钮收起
        let plain = Task { await center.approver(for: "plain").approve(reason: "rp", alwaysRule: nil) }
        let other = Task { await center.approver(for: "other").approve(reason: "ro", alwaysRule: Self.always) }
        await TestWaits.first(of: center.$pending) { $0.count == 2 }
        center.decide(taskID: "other", approved: true)
        #expect(await TestWaits.value(other) == .allowed)
        #expect(panel.onGateAlways == nil)
        panel.onGateDecision?(true)
        #expect(await TestWaits.value(plain) == .allowed)
    }

    // MARK: - 同一件任务排队(ADR-0026 第 7 节:同时读不同文件夹的图,几张放行都到放行中心,一次挂一张)

    @Test("同一件任务并发两个放行:先挂第一张,处理完再挂第二张;卡上始终只有当前这一张")
    func sameTaskQueuesByOrder() async {
        let center = TaskCardApprover()
        let first = Task { await center.approver(for: "a").approve(reason: "第一张", alwaysRule: nil) }
        await TestWaits.first(of: center.$pending) { $0.count == 1 }
        let second = Task { await center.approver(for: "a").approve(reason: "第二张", alwaysRule: nil) }
        try? await Task.sleep(for: .milliseconds(30))
        // 第二张还在排队:没有挂出来,先处理第一张
        #expect(center.pending.map(\.reason) == ["第一张"])
        center.decide(taskID: "a", approved: true)
        #expect(await TestWaits.value(first) == .allowed)
        await TestWaits.first(of: center.$pending) { $0.first?.reason == "第二张" }
        center.decide(taskID: "a", approved: false)
        #expect(await TestWaits.value(second) == .denied)
        #expect(center.pending.isEmpty)
    }

    @Test("同一件任务并发两个放行,别的任务照旧同时各等各的")
    func otherTaskStillIndependent() async {
        let center = TaskCardApprover()
        let mine1 = Task { await center.approver(for: "a").approve(reason: "a1", alwaysRule: nil) }
        await TestWaits.first(of: center.$pending) { $0.count == 1 }
        let mine2 = Task { await center.approver(for: "a").approve(reason: "a2", alwaysRule: nil) }
        let other = Task { await center.approver(for: "b").approve(reason: "b1", alwaysRule: nil) }
        await TestWaits.first(of: center.$pending) { $0.count == 2 }
        #expect(center.pending.map(\.taskID) == ["a", "b"])  // a 只挂了一张,b 各等各的
        center.decide(taskID: "a", approved: true)
        center.decide(taskID: "b", approved: true)
        #expect(await TestWaits.value(mine1) == .allowed)
        #expect(await TestWaits.value(other) == .allowed)
        await TestWaits.first(of: center.$pending) { $0.map(\.taskID) == ["a"] }
        center.decide(taskID: "a", approved: true)
        #expect(await TestWaits.value(mine2) == .allowed)
        #expect(center.pending.isEmpty)
    }

    @Test("排着的请求,时限从挂出来的那一刻起算")
    func queuedTimerStartsWhenPresented() async {
        let center = TaskCardApprover(timeout: .milliseconds(250))
        let clock = ContinuousClock()
        let first = Task { await center.approver(for: "a").approve(reason: "第一张", alwaysRule: nil) }
        await TestWaits.first(of: center.$pending) { $0.count == 1 }
        let second = Task { await center.approver(for: "a").approve(reason: "第二张", alwaysRule: nil) }
        try? await clock.sleep(for: .milliseconds(100))  // 第一张挂着等了 100ms:第二张的时限还没开始走
        let decided = clock.now
        center.decide(taskID: "a", approved: true)
        #expect(await TestWaits.value(first) == .allowed)
        #expect(await TestWaits.value(second) == .denied)
        // 第二张拿到整段 250ms(从挂出来起算):从放行第一张到它超时约 250ms;若从入队起算,只剩约 150ms
        let elapsed = clock.now - decided
        #expect(elapsed > .milliseconds(200))
        #expect(center.takeTimedOut(taskID: "a"))
    }

    @Test("排着的请求遇到运行停止:挂出来的与排着的一起立即以拒绝返回")
    func cancelFlushesQueuedOnes() async {
        let center = TaskCardApprover()
        let first = Task { await center.approver(for: "a").approve(reason: "r1", alwaysRule: nil) }
        await TestWaits.first(of: center.$pending) { $0.count == 1 }
        let second = Task { await center.approver(for: "a").approve(reason: "r2", alwaysRule: nil) }
        let third = Task { await center.approver(for: "a").approve(reason: "r3", alwaysRule: nil) }
        try? await Task.sleep(for: .milliseconds(30))
        first.cancel()
        second.cancel()
        third.cancel()
        #expect(await TestWaits.value(first) == .denied)
        #expect(await TestWaits.value(second) == .denied)
        #expect(await TestWaits.value(third) == .denied)
        #expect(center.pending.isEmpty)
        #expect(!center.takeTimedOut(taskID: "a"))  // 是停止,不是超时
    }

    @Test("超时只收挂出来的那张,排着的等它自己的时限")
    func timeoutOnlySettlesShownOne() async {
        let center = TaskCardApprover(timeout: .milliseconds(40))
        let first = Task { await center.approver(for: "a").approve(reason: "r1", alwaysRule: nil) }
        await TestWaits.first(of: center.$pending) { $0.count == 1 }
        let second = Task { await center.approver(for: "a").approve(reason: "r2", alwaysRule: nil) }
        #expect(await TestWaits.value(first) == .denied)  // 第一张超时
        await TestWaits.first(of: center.$pending) { $0.first?.reason == "r2" }  // 第二张这时才挂出来
        #expect(await TestWaits.value(second) == .denied)  // 它自己的 40ms 到点也超时
        #expect(center.pending.isEmpty)
    }
}
