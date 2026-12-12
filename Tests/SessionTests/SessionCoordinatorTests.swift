import Foundation
import Testing
@testable import Session

/// SessionCoordinator:同一时刻只有一个会话;新按下 = 取消旧会话并等它收尾;
/// 松键只路由给当前同种会话;免提切换两次 = 开/收。
@MainActor
@Suite("SessionCoordinator")
struct SessionCoordinatorTests {
    /// 记录生命周期的假模式:等松键;取消时记 cancelled;松键后可模拟一段收尾工作。
    @MainActor
    final class FakeMode: SessionMode {
        let name: String
        let log: Log
        let workAfterRelease: Duration
        /// 模拟「开麦失败立即返回」(不等松键)
        let failsToStart: Bool
        /// 模拟不可打断的收尾(在途 GUI 动作做完才返回)
        let uncancellableWork: Duration
        init(_ name: String, log: Log, workAfterRelease: Duration = .zero,
             failsToStart: Bool = false, uncancellableWork: Duration = .zero) {
            self.name = name
            self.log = log
            self.workAfterRelease = workAfterRelease
            self.failsToStart = failsToStart
            self.uncancellableWork = uncancellableWork
        }
        func run(until release: ReleaseSignal) async {
            log.add("\(name):start")
            guard !failsToStart else { log.add("\(name):failed"); return }
            await release.wait()
            guard !Task.isCancelled else { log.add("\(name):cancelled"); return }
            log.add("\(name):released")
            try? await Task.sleep(for: workAfterRelease)
            await Task { try? await Task.sleep(for: self.uncancellableWork) }.value
            log.add(Task.isCancelled ? "\(name):interrupted" : "\(name):done")
        }
    }

    @MainActor
    final class Log {
        private(set) var entries: [String] = []
        func add(_ entry: String) { entries.append(entry) }
    }

    private func makeCoordinator(log: Log, agentWork: Duration = .zero, agentUncancellable: Duration = .zero,
                                 agentFailsToStart: Bool = false) -> SessionCoordinator {
        SessionCoordinator(
            dictation: FakeMode("dictation", log: log),
            agent: FakeMode("agent", log: log, workAfterRelease: agentWork,
                            failsToStart: agentFailsToStart, uncancellableWork: agentUncancellable))
    }

    /// 让出主线程直到条件成立(最多 1s)。
    private func settle(_ condition: () -> Bool) async {
        for _ in 0..<200 where !condition() {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    @Test("按下 → 松开:模式收到松键并收尾")
    func pressRelease() async {
        let log = Log()
        let c = makeCoordinator(log: log)
        c.press(.dictation)
        c.release(.dictation)
        await c.waitForIdle()
        #expect(log.entries == ["dictation:start", "dictation:released", "dictation:done"])
    }

    @Test("松键前就松开(快速点按):信号不丢")
    func releaseBeforeRunStarts() async {
        let log = Log()
        let c = makeCoordinator(log: log)
        c.press(.agent)
        c.release(.agent)  // 此时 run 可能还没开始等
        await c.waitForIdle()
        #expect(log.entries.contains("agent:done"))
    }

    @Test("抢占:Agent 执行中按下听写 → Agent 被打断,听写在它收尾之后才开始")
    func preemption() async {
        let log = Log()
        let c = makeCoordinator(log: log, agentWork: .seconds(10))
        c.press(.agent)
        c.release(.agent)
        await settle { log.entries.contains("agent:released") }
        c.press(.dictation)
        await settle { log.entries.contains("dictation:start") }
        #expect(log.entries == ["agent:start", "agent:released", "agent:interrupted", "dictation:start"])
        c.release(.dictation)
        await c.waitForIdle()
    }

    @Test("按住期间被抢占:旧会话以取消结束")
    func preemptWhileHolding() async {
        let log = Log()
        let c = makeCoordinator(log: log)
        c.press(.dictation)
        await settle { log.entries.contains("dictation:start") }
        c.press(.agent)
        await settle { log.entries.contains("agent:start") }
        #expect(log.entries == ["dictation:start", "dictation:cancelled", "agent:start"])
        c.release(.agent)
        await c.waitForIdle()
    }

    @Test("松键只认当前同种会话")
    func releaseRoutesByKind() async {
        let log = Log()
        let c = makeCoordinator(log: log)
        c.press(.agent)
        await settle { log.entries.contains("agent:start") }
        c.release(.dictation)  // 不相干的松键
        try? await Task.sleep(for: .milliseconds(30))
        #expect(!log.entries.contains("agent:released"))
        c.release(.agent)
        await c.waitForIdle()
        #expect(log.entries.contains("agent:done"))
    }

    @Test("连按:被抢占的会话还没开始就永不开始;排队中就松开的那次提示重说")
    func rapidPresses() async {
        let log = Log()
        var missed = 0
        let c = makeCoordinator(log: log, agentWork: .seconds(10))
        c.onMissedUtterance = { missed += 1 }
        c.press(.agent)
        c.press(.dictation)
        c.press(.agent)
        c.release(.agent)
        await c.waitForIdle()
        #expect(log.entries.isEmpty)
        #expect(missed == 1)
    }

    @Test("旧会话收尾期间按住说了话:不开空会话,回调提示重说(按下已是确认按下,无需再按时长猜)")
    func missedUtterance() async {
        let log = Log()
        var missed = 0
        let c = makeCoordinator(log: log, agentUncancellable: .milliseconds(300))
        c.onMissedUtterance = { missed += 1 }
        c.press(.agent)
        c.release(.agent)
        await settle { log.entries.contains("agent:released") }
        c.press(.dictation)
        c.release(.dictation)
        await c.waitForIdle()
        #expect(!log.entries.contains("dictation:start"))
        #expect(missed == 1)
    }

    @Test("免提会话提前结束(开麦失败)后,下一次切换能重新开始")
    func handsFreeRestartsAfterEarlyExit() async {
        let log = Log()
        let c = makeCoordinator(log: log, agentFailsToStart: true)
        c.toggleHandsFree()
        await c.waitForIdle()
        c.toggleHandsFree()
        await c.waitForIdle()
        #expect(log.entries == ["agent:start", "agent:failed", "agent:start", "agent:failed"])
    }

    @Test("免提:切换一次开始收音,再切换一次 = 松键;Agent 热键的松开不影响免提会话")
    func handsFreeToggle() async {
        let log = Log()
        let c = makeCoordinator(log: log)
        c.toggleHandsFree()
        await settle { log.entries.contains("agent:start") }
        c.release(.agent)  // 不该收掉免提会话
        try? await Task.sleep(for: .milliseconds(30))
        #expect(!log.entries.contains("agent:released"))
        c.toggleHandsFree()
        await c.waitForIdle()
        #expect(log.entries == ["agent:start", "agent:released", "agent:done"])
    }

    @Test("interrupt:打断当前会话")
    func explicitCancel() async {
        let log = Log()
        let c = makeCoordinator(log: log, agentWork: .seconds(10))
        c.press(.agent)
        c.release(.agent)
        await settle { log.entries.contains("agent:released") }
        c.interrupt()
        await c.waitForIdle()
        #expect(log.entries.last == "agent:interrupted")
    }

    // MARK: - 工单 08:点按

    @Test("点按 = interrupt:有会话在跑 → 打断,不开新会话;空闲 → 什么都不发生")
    func tapInterrupts() async {
        let log = Log()
        let c = makeCoordinator(log: log, agentWork: .seconds(10))
        c.interrupt()                       // 空闲点按:无事
        await c.waitForIdle()
        #expect(log.entries.isEmpty)

        c.press(.agent)
        c.release(.agent)
        await settle { log.entries.contains("agent:released") }
        c.interrupt()
        await c.waitForIdle()
        #expect(log.entries == ["agent:start", "agent:released", "agent:interrupted"])
    }

}

// MARK: - 事件会话入口(M1 / ADR-0015.4 会话层统一)

extension SessionCoordinatorTests {
    @Test("事件会话:可独立起跑;语音按下即被打断")
    func eventSessionInterruptedByVoice() async {
        let log = Log()
        let coordinator = makeCoordinator(log: log)
        coordinator.runEventAgent {
            log.add("event:started")
            // 挂住模拟长任务,直到被取消
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(10))
            }
            log.add("event:cancelled")
        }
        await settle { log.entries.contains("event:started") }
        #expect(log.entries.contains("event:started"))

        coordinator.press(.agent)  // 语音按下:事件会话必须让位
        await settle { log.entries.contains("agent:start") }
        #expect(log.entries.contains("event:cancelled"))  // 被打断且收尾
        #expect(log.entries.contains("agent:start"))      // 语音会话接管

        coordinator.release(.agent)
        await coordinator.waitForIdle()
    }

    @Test("事件会话进行中再来的事件:同样排队等收尾(单会话仲裁不变)")
    func eventSessionQueuesBehindActive() async {
        let log = Log()
        let coordinator = makeCoordinator(log: log)
        coordinator.runEventAgent {
            log.add("event:one")
            while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(10)) }
            log.add("event:one:cancelled")
        }
        await settle { log.entries.contains("event:one") }
        coordinator.runEventAgent { log.add("event:two") }  // 前一个被打断
        await coordinator.waitForIdle()
        #expect(log.entries.contains("event:one:cancelled"))
        #expect(log.entries.contains("event:two"))
    }

    @Test("文字消息排队时被新会话抢占:这一轮不开始,回调告知;后来者照常跑;会话计数含被抢占的")
    func typedQueuedThenPreemptedReportsSkip() async {
        let log = Log()
        let coordinator = makeCoordinator(log: log, agentUncancellable: .milliseconds(150))
        coordinator.press(.agent)
        await settle { log.entries.contains("agent:start") }
        coordinator.release(.agent)
        await settle { log.entries.contains("agent:released") }  // 旧会话在不可打断的收尾里
        var skipped = false
        coordinator.runTyped(steer: { false }, { log.add("typed:A") }, onSkipped: { skipped = true })
        coordinator.press(.dictation)  // 按住听写:抢占排队中的文字消息
        await settle { log.entries.contains("dictation:start") }
        coordinator.release(.dictation)
        await coordinator.waitForIdle()
        #expect(skipped)
        #expect(!log.entries.contains("typed:A"))
        #expect(log.entries.contains("dictation:done"))
        #expect(coordinator.sessionCount == 3)
    }

    // MARK: - 插队(ADR-0024 4.4):打字不打断

    @Test("Agent 在跑时打字:插进去,不开新会话、不打断")
    func typedSteersIntoRunningAgent() async {
        let log = Log()
        let coordinator = makeCoordinator(log: log)
        coordinator.press(.agent)
        await settle { log.entries.contains("agent:start") }
        var steered = 0
        coordinator.runTyped(steer: { steered += 1; return true }, { log.add("typed:run") })
        #expect(steered == 1)
        #expect(coordinator.sessionCount == 1)
        coordinator.release(.agent)
        await coordinator.waitForIdle()
        #expect(log.entries == ["agent:start", "agent:released", "agent:done"])
    }

    @Test("Agent 没接住(还在收音或正在收尾):排在它之后开一轮,不取消它")
    func typedQueuesBehindAgentWithoutCancelling() async {
        let log = Log()
        let coordinator = makeCoordinator(log: log, agentWork: .milliseconds(80))
        coordinator.press(.agent)
        await settle { log.entries.contains("agent:start") }
        coordinator.release(.agent)
        await settle { log.entries.contains("agent:released") }
        coordinator.runTyped(steer: { false }, { log.add("typed:run") })
        await coordinator.waitForIdle()
        #expect(log.entries == ["agent:start", "agent:released", "agent:done", "typed:run"])
    }

    @Test("听写进行中打字:不插队(不是 Agent)、不取消听写,等它结束再开一轮")
    func typedWaitsForDictation() async {
        let log = Log()
        let coordinator = makeCoordinator(log: log)
        coordinator.press(.dictation)
        await settle { log.entries.contains("dictation:start") }
        var steered = 0
        coordinator.runTyped(steer: { steered += 1; return true }, { log.add("typed:run") })
        #expect(steered == 0)
        coordinator.release(.dictation)
        await coordinator.waitForIdle()
        #expect(log.entries == ["dictation:start", "dictation:released", "dictation:done", "typed:run"])
    }

    @Test("Agent 还在收音时打字(没插进去):排在后面,松键仍路由给收音的那一场")
    func typedQueuedKeepsKeyRouting() async {
        let log = Log()
        let coordinator = makeCoordinator(log: log)
        coordinator.press(.agent)
        await settle { log.entries.contains("agent:start") }
        coordinator.runTyped(steer: { false }, { log.add("typed:run") })
        coordinator.release(.agent)
        await coordinator.waitForIdle()
        #expect(log.entries == ["agent:start", "agent:released", "agent:done", "typed:run"])
    }

    @Test("有排队中的打字时,后来的打字也排队、不插队:先打的先处理")
    func laterTypedQueuesBehindQueuedTyped() async {
        let log = Log()
        let coordinator = makeCoordinator(log: log)
        coordinator.press(.agent)
        await settle { log.entries.contains("agent:start") }
        var inboxOpen = false  // A 来时 Agent 还在收音(收件口没开)
        coordinator.runTyped(steer: { inboxOpen }, { log.add("typed:A") })
        inboxOpen = true       // 之后收件口开了:B 若插队就会先于 A
        var steeredB = false
        coordinator.runTyped(steer: { steeredB = true; return inboxOpen }, { log.add("typed:B") })
        #expect(!steeredB)
        coordinator.release(.agent)
        await coordinator.waitForIdle()
        #expect(log.entries == ["agent:start", "agent:released", "agent:done", "typed:A", "typed:B"])
    }

    @Test("空闲时打字:直接开一轮")
    func typedStartsWhenIdle() async {
        let log = Log()
        let coordinator = makeCoordinator(log: log)
        coordinator.runTyped(steer: { Issue.record("空闲时不该插队"); return true }, { log.add("typed:run") })
        await coordinator.waitForIdle()
        #expect(log.entries == ["typed:run"])
    }

    @Test("排队中的文字消息被打断:连带停掉它前面那场,自己不开始")
    func interruptQueuedTypedCascades() async {
        let log = Log()
        let coordinator = makeCoordinator(log: log, agentWork: .seconds(10))
        coordinator.press(.agent)
        coordinator.release(.agent)
        await settle { log.entries.contains("agent:released") }
        var skipped = false
        coordinator.runTyped(steer: { false }, { log.add("typed:run") }, onSkipped: { skipped = true })
        coordinator.interrupt()
        await coordinator.waitForIdle()
        #expect(skipped)
        #expect(log.entries.last == "agent:interrupted")
        #expect(!log.entries.contains("typed:run"))
    }

    @Test("会话忙闲通知:开始报 true、全部结束报 false;抢占接力期间不误报空闲")
    func activityChanges() async {
        let log = Log()
        let coordinator = makeCoordinator(log: log)
        var changes: [Bool] = []
        coordinator.onActivityChanged = { changes.append($0) }
        coordinator.press(.agent)
        await settle { log.entries.contains("agent:start") }
        coordinator.press(.dictation)  // 抢占:旧的收尾、新的接上
        await settle { log.entries.contains("dictation:start") }
        coordinator.release(.dictation)
        await coordinator.waitForIdle()
        #expect(changes == [true, false])
    }

    @Test("打断后卡住的判定:同一场还在才算;打断后马上开了新会话不算")
    func stuckOnlyForSameSession() async {
        let log = Log()
        let coordinator = makeCoordinator(log: log)
        coordinator.press(.agent)
        await settle { log.entries.contains("agent:start") }
        let count = coordinator.sessionCount
        #expect(coordinator.isStuck(since: count))  // 打断前:同一场还在
        coordinator.interrupt()
        await coordinator.waitForIdle()
        #expect(!coordinator.isStuck(since: count))  // 已收尾
        coordinator.press(.agent)  // 马上重说
        await settle { log.entries.filter { $0 == "agent:start" }.count == 2 }
        #expect(!coordinator.isStuck(since: count))  // 新会话,不算卡住
        coordinator.release(.agent)
        await coordinator.waitForIdle()
    }
}
