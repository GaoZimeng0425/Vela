import AgentCore
import Combine
import Foundation
import StatusSurface
import Testing
import TestWaits
@testable import Session

/// 放行挂任务卡(ADR-0024 4.2 第 6 条):多件各等各的;恰好一件在等时浮窗也出按钮。
/// 「始终允许」(ADR-0025):说得清范围的规则多一个按钮,回答三态。
/// 按请求编号寻址(ADR-0036 第 3.5 节):每张卡一个编号,按编号答、先到者生效,结局推一次。
@MainActor
@Suite("TaskCardApprover", .timeLimit(.minutes(1)))
struct TaskCardApproverTests {
    final class Panel: StatusPresenting, ObservableObject {
        var gateChoices: GateChoices?
        @Published var shown: [SessionPhase] = []
        func show(_ phase: SessionPhase) { shown.append(phase) }
    }

    /// 挂出 / 结局的流水(组装根回调的记号)
    @MainActor
    final class Log {
        var pending: [TaskCardApprover.Pending] = []
        var settled: [(card: TaskCardApprover.Pending, outcome: TaskCardApprover.Outcome)] = []
        /// 挂出与结局按发生的先后混排("p" / "s" 前缀)
        var flow: [String] = []

        func clear() { pending = []; settled = []; flow = [] }
    }

    /// 放行的时限由测试说了算:每挂出一张卡就来等一次,`expire` 说到点才到点,不看墙钟
    @MainActor
    final class ManualTimeouts: ObservableObject {
        /// 来等过的时限,按先后
        @Published private(set) var asked: [Duration] = []
        private var waiting: [CheckedContinuation<Void, Never>] = []

        func wait(_ limit: Duration) async {
            await withCheckedContinuation { waiting.append($0); asked.append(limit) }
        }

        /// 最早来等的那张到点
        func expire() { waiting.removeFirst().resume() }
    }

    /// 说得清范围的一条规则
    private static let always = AlwaysRule(key: "run-script:git status", scope: "命令头「git status」")

    /// 按任务号找到挂着的请求、按编号答(测试辅助;这件任务没挂着就什么都不做)
    @discardableResult
    private func decide(_ center: TaskCardApprover, taskID: String, approved: Bool) -> TaskCardApprover.AnswerResult? {
        guard let card = center.pending.first(where: { $0.taskID == taskID }) else { return nil }
        return center.answer(requestID: card.requestID, decision: approved ? .allowed : .denied, from: .mac)
    }

    /// 同上,「始终允许」
    @discardableResult
    private func alwaysAllow(_ center: TaskCardApprover, taskID: String) -> TaskCardApprover.AnswerResult? {
        guard let card = center.pending.first(where: { $0.taskID == taskID }) else { return nil }
        return center.answer(requestID: card.requestID, decision: .always, from: .mac)
    }

    @Test("两件同时等:各自的卡各自放行,互不影响")
    func independentTasks() async {
        let center = TaskCardApprover()
        let a = Task { await center.approver(for: "a").approve(reason: "执行命令?ls", alwaysRule: nil) }
        let b = Task { await center.approver(for: "b").approve(reason: "退出「备忘录」?", alwaysRule: nil) }
        await TestWaits.first(of: center.$pending) { $0.count == 2 }
        decide(center, taskID: "b", approved: false)
        decide(center, taskID: "a", approved: true)
        #expect(await TestWaits.value(a) == .allowed)
        #expect(await TestWaits.value(b) == .denied)
        #expect(center.pending.isEmpty)
    }

    @Test("等过时限按拒绝;记下是超时(取走即清),手动拒绝的不算")
    func timesOut() async {
        let center = TaskCardApprover(timeout: .milliseconds(20))
        let a = Task { await center.approver(for: "a").approve(reason: "r", alwaysRule: nil) }
        #expect(await TestWaits.value(a) == .expired)
        #expect(center.pending.isEmpty)
        #expect(center.takeTimedOut(taskID: "a"))
        #expect(!center.takeTimedOut(taskID: "a"))
        let manual = TaskCardApprover()
        let b = Task { await manual.approver(for: "b").approve(reason: "r", alwaysRule: nil) }
        await TestWaits.first(of: manual.$pending) { $0.count == 1 }
        decide(manual, taskID: "b", approved: false)
        #expect(await TestWaits.value(b) == .denied)
        #expect(!manual.takeTimedOut(taskID: "b"))
        #expect(TaskCardApprover().timeoutDescription == "30 分钟")
    }

    @Test("两件在等,放行 A 后浮窗显示 B 并带按钮;B 也放行了直接交回空闲,不过一下别的样子")
    func approvingOneKeepsOther() async {
        let panel = Panel()
        let center = TaskCardApprover(status: panel)
        let a = Task { await center.approver(for: "a").approve(reason: "ra", alwaysRule: nil) }
        await TestWaits.first(of: center.$pending) { $0.count == 1 }
        let b = Task { await center.approver(for: "b").approve(reason: "rb", alwaysRule: nil) }
        await TestWaits.first(of: center.$pending) { $0.count == 2 }
        decide(center, taskID: "a", approved: true)
        #expect(await TestWaits.value(a) == .allowed)
        #expect(panel.shown.last == .awaitingApproval(.one(reason: "rb")))
        panel.gateChoices?.approve?()
        #expect(await TestWaits.value(b) == .allowed)
        #expect(panel.shown.suffix(2) == [.awaitingApproval(.one(reason: "rb")), .idle])
    }

    @Test("在等的归 0(拒绝 / 超时 / 停止):收起浮窗上的放行按钮")
    func panelCollapsesWhenNoneLeft() async {
        let panel = Panel()
        let center = TaskCardApprover(timeout: .milliseconds(20), status: panel)
        let a = Task { await center.approver(for: "a").approve(reason: "r", alwaysRule: Self.always) }
        #expect(await TestWaits.value(a) == .expired)
        #expect(panel.gateChoices == nil)
        #expect(panel.shown.last == .idle)
        let stopped = Panel()
        let other = TaskCardApprover(status: stopped)
        let waiting = Task { await other.approver(for: "b").approve(reason: "r", alwaysRule: Self.always) }
        await TestWaits.first(of: other.$pending) { $0.count == 1 }
        waiting.cancel()
        #expect(await TestWaits.value(waiting) == .expired)
        await TestWaits.first(of: stopped.$shown) { $0.last == .idle }
        #expect(stopped.gateChoices == nil)
    }

    @Test("运行被停止:在等的放行立即以拒绝返回")
    func cancelled() async {
        let center = TaskCardApprover()
        let waiting = Task { await center.approver(for: "a").approve(reason: "r", alwaysRule: nil) }
        await TestWaits.first(of: center.$pending) { $0.count == 1 }
        waiting.cancel()
        #expect(await TestWaits.value(waiting) == .expired)
        await TestWaits.first(of: center.$pending) { $0.isEmpty }
    }

    @Test("恰好一件在等:浮窗出按钮,点了就是这一件;两件时浮窗只提示去卡上")
    func panelButtons() async {
        let panel = Panel()
        let center = TaskCardApprover(status: panel)
        let a = Task { await center.approver(for: "a").approve(reason: "执行命令?ls", alwaysRule: nil) }
        await TestWaits.first(of: center.$pending) { $0.count == 1 }
        #expect(panel.shown.last == .awaitingApproval(.one(reason: "执行命令?ls")))
        let b = Task { await center.approver(for: "b").approve(reason: "r2", alwaysRule: Self.always) }
        await TestWaits.first(of: center.$pending) { $0.count == 2 }
        #expect(panel.gateChoices == nil)
        #expect(panel.shown.last == .awaitingApproval(.several(count: 2)))
        decide(center, taskID: "b", approved: false)
        #expect(await TestWaits.value(b) == .denied)
        panel.gateChoices?.approve?() // 只剩 a:浮窗按钮放的是 a
        #expect(await TestWaits.value(a) == .allowed)
        #expect(panel.gateChoices == nil)
    }

    // MARK: - 本次一直同意(ADR-0025 第 9 节)

    @Test("浮窗上带着范围与「本次一直同意」,点了回答就是它")
    func conversationFromPanel() async {
        let panel = Panel()
        let center = TaskCardApprover(status: panel)
        let a = Task { await center.approver(for: "a").approve(ApprovalRequest(reason: "r", conversationScope: "普通命令")) }
        await TestWaits.first(of: center.$pending) { $0.count == 1 }
        #expect(panel.gateChoices?.conversation.scope == "普通命令")
        #expect(panel.gateChoices?.approve != nil)
        panel.gateChoices?.conversation.choose()
        #expect(await TestWaits.value(a) == .session)
        #expect(panel.gateChoices == nil)
    }

    @Test("只问前台的卡:浮窗不给「放行」")
    func foregroundOnlyHasNoApprove() async {
        let panel = Panel()
        let center = TaskCardApprover(status: panel)
        let a = Task {
            await center.approver(for: "a").approve(ApprovalRequest(reason: "r", conversationScope: "用前台,不分应用", offersOnce: false))
        }
        await TestWaits.first(of: center.$pending) { $0.count == 1 }
        #expect(panel.gateChoices != nil)
        #expect(panel.gateChoices?.approve == nil)
        panel.gateChoices?.conversation.choose()
        #expect(await TestWaits.value(a) == .session)
    }

    // MARK: - 始终允许(ADR-0025)

    @Test("浮窗上点「始终允许»:按放行处理、回答带「始终」;卡上与浮窗上都带着范围说明;浮窗直接交回空闲")
    func alwaysFromPanel() async {
        let panel = Panel()
        let center = TaskCardApprover(status: panel)
        let a = Task { await center.approver(for: "a").approve(reason: "执行命令?\ngit status -s", alwaysRule: Self.always) }
        await TestWaits.first(of: center.$pending) { $0.count == 1 }
        #expect(center.pending.first?.alwaysScope == "命令头「git status」")
        // 浮窗上显示的是整条命令;交给它的范围说明说的是记住的那一条
        #expect(panel.gateChoices?.always?.scope == "命令头「git status」")
        panel.gateChoices?.always?.choose()
        #expect(await TestWaits.value(a) == .always)
        #expect(center.pending.isEmpty)
        #expect(panel.gateChoices?.always == nil)
        #expect(panel.shown == [.awaitingApproval(.one(reason: "执行命令?\ngit status -s")), .idle])
    }

    @Test("放行之后还有别的来源在说话:浮窗接着显示它的,中间不过一下别的样子")
    func answeredGateFallsBackToOtherSource() async {
        let panel = Panel()
        let arbiter = StatusArbiter(panel: panel)
        let center = TaskCardApprover(status: arbiter.presenter(for: .approval))
        arbiter.presenter(for: .mainAgent).show(.thinking(detail: "想"))
        let a = Task { await center.approver(for: "a").approve(reason: "ra", alwaysRule: nil) }
        _ = await TestWaits.first(of: center.$pending) { $0.count == 1 }
        panel.gateChoices?.approve?()
        #expect(await TestWaits.value(a) == .allowed)
        #expect(panel.shown == [.thinking(detail: "想"), .awaitingApproval(.one(reason: "ra")), .thinking(detail: "想")])
    }

    @Test("任务卡上点「始终允许」")
    func alwaysFromCard() async {
        let center = TaskCardApprover()
        let b = Task { await center.approver(for: "b").approve(reason: "r", alwaysRule: Self.always) }
        await TestWaits.first(of: center.$pending) { $0.count == 1 }
        alwaysAllow(center, taskID: "b")
        #expect(await TestWaits.value(b) == .always)
    }

    @Test("说不清范围的规则:卡上没有范围说明、浮窗也没有「始终允许」回调;编号不认识 / 答「始终允许」而没范围都不生效")
    func noAlwaysOption() async throws {
        let panel = Panel()
        let center = TaskCardApprover(status: panel)
        let a = Task { await center.approver(for: "a").approve(reason: "执行命令?\ngit status; rm -rf ~", alwaysRule: nil) }
        await TestWaits.first(of: center.$pending) { $0.count == 1 }
        #expect(center.pending.first?.alwaysScope == nil)
        #expect(panel.gateChoices?.always == nil)
        // 编号不认识:回没生效
        #expect(center.answer(requestID: "不认识的编号", decision: .allowed, from: .mac) == .notPending)
        // 没有可记范围的卡答「始终允许」:回 alwaysNotOffered,请求仍挂着
        let card = try #require(center.pending.first)
        #expect(center.answer(requestID: card.requestID, decision: .always, from: .mac) == .alwaysNotOffered)
        #expect(center.pending.count == 1)
        decide(center, taskID: "a", approved: true)
        #expect(await TestWaits.value(a) == .allowed)
    }

    @Test("浮窗的「始终允许」跟着当前显示的那一件走:换成不能始终允许的那件就收起")
    func panelAlwaysFollowsTheOneShown() async {
        let panel = Panel()
        let center = TaskCardApprover(status: panel)
        let compound = Task { await center.approver(for: "compound").approve(reason: "rc", alwaysRule: nil) }
        await TestWaits.first(of: center.$pending) { $0.count == 1 }
        #expect(panel.gateChoices?.always == nil)
        let listed = Task { await center.approver(for: "listed").approve(reason: "rl", alwaysRule: Self.always) }
        await TestWaits.first(of: center.$pending) { $0.count == 2 }
        #expect(panel.gateChoices?.always == nil) // 两件在等:浮窗只提示去卡上
        decide(center, taskID: "compound", approved: false)
        #expect(await TestWaits.value(compound) == .denied)
        #expect(panel.gateChoices?.always != nil) // 只剩能始终允许的那件
        panel.gateChoices?.always?.choose()
        #expect(await TestWaits.value(listed) == .always)
        // 反过来:剩下的是不能始终允许的那件,按钮收起
        let plain = Task { await center.approver(for: "plain").approve(reason: "rp", alwaysRule: nil) }
        let other = Task { await center.approver(for: "other").approve(reason: "ro", alwaysRule: Self.always) }
        await TestWaits.first(of: center.$pending) { $0.count == 2 }
        decide(center, taskID: "other", approved: true)
        #expect(await TestWaits.value(other) == .allowed)
        #expect(panel.gateChoices?.always == nil)
        panel.gateChoices?.approve?()
        #expect(await TestWaits.value(plain) == .allowed)
    }

    // MARK: - 同一件任务排队(ADR-0026 第 7 节:同时读不同文件夹的图,几张放行都到放行中心,一次挂一张)

    @Test("同一件任务并发两个放行:先挂第一张,处理完再挂第二张;卡上始终只有当前这一张")
    func sameTaskQueuesByOrder() async {
        let center = TaskCardApprover()
        let first = Task { await center.approver(for: "a").approve(reason: "第一张", alwaysRule: nil) }
        await TestWaits.first(of: center.$pending) { $0.count == 1 }
        let second = Task { await center.approver(for: "a").approve(reason: "第二张", alwaysRule: nil) }
        _ = await TestWaits.untilOnMain { center.waitingCount == 2 }
        // 第二张还在排队:没有挂出来,先处理第一张
        #expect(center.pending.map(\.reason) == ["第一张"])
        decide(center, taskID: "a", approved: true)
        #expect(await TestWaits.value(first) == .allowed)
        await TestWaits.first(of: center.$pending) { $0.first?.reason == "第二张" }
        decide(center, taskID: "a", approved: false)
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
        #expect(center.pending.map(\.taskID) == ["a", "b"]) // a 只挂了一张,b 各等各的
        decide(center, taskID: "a", approved: true)
        decide(center, taskID: "b", approved: true)
        #expect(await TestWaits.value(mine1) == .allowed)
        #expect(await TestWaits.value(other) == .allowed)
        await TestWaits.first(of: center.$pending) { $0.map(\.taskID) == ["a"] }
        decide(center, taskID: "a", approved: true)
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
        try? await clock.sleep(for: .milliseconds(100)) // 第一张挂着等了 100ms:第二张的时限还没开始走
        let decided = clock.now
        decide(center, taskID: "a", approved: true)
        #expect(await TestWaits.value(first) == .allowed)
        #expect(await TestWaits.value(second) == .expired)
        // 第二张拿到整段 250ms(从挂出来起算):从放行第一张到它超时约 250ms;若从入队起算,只剩约 150ms
        let elapsed = clock.now - decided
        #expect(elapsed > .milliseconds(200))
        #expect(center.takeTimedOut(taskID: "a"))
    }

    @Test("在等的件数算上同一件任务里排着的:卡上只挂一张也数得出,浮窗上写的是同一个数;答一张少一张")
    func waitingCountIncludesQueued() async {
        let panel = Panel()
        let center = TaskCardApprover(status: panel)
        let first = Task { await center.approver(for: "a").approve(reason: "a1", alwaysRule: nil) }
        await TestWaits.first(of: center.$pending) { $0.count == 1 }
        let other = Task { await center.approver(for: "b").approve(reason: "b1", alwaysRule: nil) }
        await TestWaits.first(of: center.$pending) { $0.count == 2 }
        let queued = Task { await center.approver(for: "a").approve(reason: "a2", alwaysRule: nil) }
        _ = await TestWaits.untilOnMain { center.waitingCount == 3 }
        #expect(center.pending.map(\.reason) == ["a1", "b1"])
        #expect(panel.shown.last == .awaitingApproval(.several(count: 3)))
        decide(center, taskID: "b", approved: true)
        #expect(await TestWaits.value(other) == .allowed)
        #expect(center.waitingCount == 2)
        queued.cancel() // 运行停止:挂着的与排着的一起收
        #expect(await TestWaits.value(first) == .expired)
        #expect(await TestWaits.value(queued) == .expired)
        #expect(center.waitingCount == 0)
    }

    @Test("排着的请求,卡上的挂出时刻与截止时刻也从挂出来算:手机照它显示还剩多久")
    func queuedCardTimesStartWhenPresented() async throws {
        final class Asked { var count = 0 }
        let asked = Asked()
        let center = TaskCardApprover(makeRequestID: { asked.count += 1; return "r\(asked.count)" })
        let first = Task { await center.approver(for: "a").approve(reason: "第一张", alwaysRule: nil) }
        await TestWaits.first(of: center.$pending) { $0.count == 1 }
        let second = Task { await center.approver(for: "a").approve(reason: "第二张", alwaysRule: nil) }
        _ = await TestWaits.untilOnMain { asked.count == 2 } // 已经问过、排上了
        let answered = Date.now
        decide(center, taskID: "a", approved: true)
        #expect(await TestWaits.value(first) == .allowed)
        await TestWaits.first(of: center.$pending) { $0.first?.reason == "第二张" }
        let card = try #require(center.pending.first)
        #expect(card.createdAt >= answered)
        #expect(abs(card.deadline.timeIntervalSince(card.createdAt) - 1_800) < 0.001)
        decide(center, taskID: "a", approved: false)
        #expect(await TestWaits.value(second) == .denied)
    }

    @Test("排着的请求遇到运行停止:挂出来的与排着的一起立即以拒绝返回")
    func cancelFlushesQueuedOnes() async {
        let center = TaskCardApprover()
        let first = Task { await center.approver(for: "a").approve(reason: "r1", alwaysRule: nil) }
        await TestWaits.first(of: center.$pending) { $0.count == 1 }
        let second = Task { await center.approver(for: "a").approve(reason: "r2", alwaysRule: nil) }
        let third = Task { await center.approver(for: "a").approve(reason: "r3", alwaysRule: nil) }
        _ = await TestWaits.untilOnMain { center.waitingCount == 3 } // 后两张都排上了队再停
        first.cancel()
        second.cancel()
        third.cancel()
        #expect(await TestWaits.value(first) == .expired)
        #expect(await TestWaits.value(second) == .expired)
        #expect(await TestWaits.value(third) == .expired)
        #expect(center.pending.isEmpty)
        #expect(!center.takeTimedOut(taskID: "a")) // 是停止,不是超时
    }

    @Test("超时只收挂出来的那张,排着的等它自己的时限")
    func timeoutOnlySettlesShownOne() async {
        let timeouts = ManualTimeouts()
        let center = TaskCardApprover(timeout: .seconds(60), sleep: { await timeouts.wait($0) })
        let first = Task { await center.approver(for: "a").approve(reason: "r1", alwaysRule: nil) }
        _ = await TestWaits.first(of: timeouts.$asked) { $0.count == 1 }
        let second = Task { await center.approver(for: "a").approve(reason: "r2", alwaysRule: nil) }
        _ = await TestWaits.untilOnMain { center.waitingCount == 2 } // 第二张排上了再让第一张到点
        #expect(timeouts.asked == [.seconds(60)]) // 排着的还没开始算
        timeouts.expire()
        #expect(await TestWaits.value(first) == .expired) // 第一张超时
        _ = await TestWaits.first(of: timeouts.$asked) { $0.count == 2 } // 第二张挂出来,从头等它自己的时限
        #expect(center.pending.map(\.reason) == ["r2"])
        #expect(timeouts.asked == [.seconds(60), .seconds(60)])
        timeouts.expire()
        #expect(await TestWaits.value(second) == .expired)
        #expect(center.pending.isEmpty)
    }

    // MARK: - 按请求编号(ADR-0036 第 3.5 节)

    @Test("每挂一张卡一个新编号:同一件任务连挂两张编号不同;编号是小写")
    func freshIDPerCard() async throws {
        let center = TaskCardApprover()
        let first = Task { await center.approver(for: "a").approve(reason: "第一张", alwaysRule: nil) }
        await TestWaits.first(of: center.$pending) { $0.count == 1 }
        let firstID = try #require(center.pending.first?.requestID)
        #expect(firstID == firstID.lowercased())
        let second = Task { await center.approver(for: "a").approve(reason: "第二张", alwaysRule: nil) }
        decide(center, taskID: "a", approved: true)
        #expect(await TestWaits.value(first) == .allowed)
        await TestWaits.first(of: center.$pending) { $0.first?.reason == "第二张" }
        #expect(center.pending.first?.requestID != firstID)
        decide(center, taskID: "a", approved: false)
        #expect(await TestWaits.value(second) == .denied)
    }

    @Test("按编号答、先到者生效:Mac 与手机同时答,只有第一个生效,后来的回没生效")
    func firstAnswerWins() async throws {
        let center = TaskCardApprover()
        let log = Log()
        center.onSettled = { log.settled.append(($0, $1)) }
        let a = Task { await center.approver(for: "a").approve(reason: "r", alwaysRule: nil) }
        await TestWaits.first(of: center.$pending) { $0.count == 1 }
        let id = try #require(center.pending.first?.requestID)
        // 手机先答,Mac 后答:只有手机那份生效
        #expect(center.answer(requestID: id, decision: .allowed, from: .phone) == .answered)
        #expect(center.answer(requestID: id, decision: .denied, from: .mac) == .notPending)
        #expect(await TestWaits.value(a) == .allowed)
        #expect(log.settled.map(\.outcome) == [.answered(.allowed, from: .phone)])
        // 已结束的再答:没生效
        #expect(center.answer(requestID: id, decision: .allowed, from: .mac) == .notPending)
        #expect(log.settled.count == 1)
    }

    @Test("结局按拒绝给运行器:拒绝与超时的卡片收尾都交 false")
    func settledCallbackDrivesRunnerProgress() async {
        let center = TaskCardApprover(timeout: .milliseconds(30))
        var settles: [Bool] = []
        let a = Task {
            await center.approver(for: "a", onPending: {}, onSettled: { settles.append($0) })
                .approve(reason: "r", alwaysRule: nil)
        }
        #expect(await TestWaits.value(a) == .expired) // 超时
        #expect(settles == [false])
    }

    @Test("超时:推一次 .timedOut;之后按编号答不生效")
    func timeoutPushesTimedOutOnce() async throws {
        let center = TaskCardApprover(timeout: .milliseconds(30))
        let log = Log()
        center.onSettled = { log.settled.append(($0, $1)) }
        let a = Task { await center.approver(for: "a").approve(reason: "r", alwaysRule: nil) }
        await TestWaits.first(of: center.$pending) { $0.count == 1 }
        let id = try #require(center.pending.first?.requestID)
        #expect(await TestWaits.value(a) == .expired)
        #expect(log.settled.map(\.outcome) == [.timedOut])
        #expect(center.takeTimedOut(taskID: "a"))
        #expect(center.answer(requestID: id, decision: .allowed, from: .phone) == .notPending)
        #expect(log.settled.count == 1) // 不多推
    }

    @Test("运行被停止:推一次 .runStopped,不是超时;之后再答不生效")
    func stopPushesRunStoppedOnce() async throws {
        let center = TaskCardApprover()
        let log = Log()
        center.onSettled = { log.settled.append(($0, $1)) }
        let a = Task { await center.approver(for: "a").approve(reason: "r", alwaysRule: nil) }
        await TestWaits.first(of: center.$pending) { $0.count == 1 }
        let id = try #require(center.pending.first?.requestID)
        a.cancel()
        #expect(await TestWaits.value(a) == .expired)
        #expect(log.settled.map(\.outcome) == [.runStopped])
        #expect(!center.takeTimedOut(taskID: "a"))
        #expect(center.answer(requestID: id, decision: .allowed, from: .phone) == .notPending)
        #expect(log.settled.count == 1)
    }

    @Test("每张挂出的卡恰好推一次挂出与一次结局:排队三张,流水顺序对")
    func oneOutcomePerCard() async throws {
        let center = TaskCardApprover()
        let log = Log()
        center.onPending = { log.pending.append($0); log.flow.append("p \($0.requestID)") }
        center.onSettled = { log.settled.append(($0, $1)); log.flow.append("s \($0.requestID)") }

        let first = Task { await center.approver(for: "a").approve(reason: "r1", alwaysRule: nil) }
        await TestWaits.first(of: center.$pending) { $0.count == 1 }
        let id1 = try #require(center.pending.first?.requestID)
        // 等第二张排上了再问第三张:两个 Task 谁先跑没有保证,同时起的话次序说不准
        let second = Task { await center.approver(for: "a").approve(reason: "r2", alwaysRule: nil) }
        _ = await TestWaits.untilOnMain { center.waitingCount == 2 }
        let third = Task { await center.approver(for: "a").approve(reason: "r3", alwaysRule: nil) }
        _ = await TestWaits.untilOnMain { center.waitingCount == 3 }

        // 逐张处理:每一张都等到它挂出来再动手
        decide(center, taskID: "a", approved: true) // 第一张:放行
        #expect(await TestWaits.value(first) == .allowed)
        await TestWaits.first(of: center.$pending) { $0.first?.reason == "r2" }
        let id2 = try #require(center.pending.first?.requestID)
        decide(center, taskID: "a", approved: false) // 第二张:拒绝
        #expect(await TestWaits.value(second) == .denied)
        await TestWaits.first(of: center.$pending) { $0.first?.reason == "r3" }
        let id3 = try #require(center.pending.first?.requestID)
        third.cancel() // 第三张:运行被停
        #expect(await TestWaits.value(third) == .expired)

        // 三张卡,三笔挂出三笔结局,顺序是挂出 → 结局 → 下一张挂出
        #expect(Set([id1, id2, id3]).count == 3)
        #expect(log.pending.map(\.requestID) == [id1, id2, id3])
        let outcomes: [TaskCardApprover.Outcome] = [.answered(.allowed, from: .mac),
                                                    .answered(.denied, from: .mac),
                                                    .runStopped]
        #expect(log.settled.map(\.outcome) == outcomes)
        #expect(log.settled.map(\.card.requestID) == [id1, id2, id3])
        #expect(log.flow == ["p \(id1)", "s \(id1)", "p \(id2)", "s \(id2)", "p \(id3)", "s \(id3)"])
    }

    @Test("卡上带挂出时刻与时限:时限是挂出后一个缺省时限(30 分钟)")
    func cardCarriesTimes() async throws {
        let center = TaskCardApprover()
        let a = Task { await center.approver(for: "a").approve(reason: "r", alwaysRule: nil) }
        await TestWaits.first(of: center.$pending) { $0.count == 1 }
        let card = try #require(center.pending.first)
        #expect(card.deadline.timeIntervalSince(card.createdAt) == 1_800)
        // 结局交给的卡与挂出的是同一张
        let log = Log()
        center.onSettled = { log.settled.append(($0, $1)) }
        decide(center, taskID: "a", approved: true)
        #expect(await TestWaits.value(a) == .allowed)
        #expect(log.settled.first?.card == card)
    }
}
