import Foundation
import Testing
import TestWaits
@testable import Session

/// SessionCoordinator:同一时刻只有一个会话;新按下 = 取消旧会话并等它收尾;
/// 松键只路由给当前同种会话;免提切换两次 = 开/收。
@MainActor
@Suite("SessionCoordinator", .timeLimit(.minutes(1)))
struct SessionCoordinatorTests {
    /// 记录生命周期的假模式:等松键;取消时记 cancelled;松键后可模拟一段收尾工作。
    /// 收尾工作不按时长模拟:可打断的一直做到被取消,不可打断的等测试打开闸门——结果不随调度快慢变
    @MainActor
    final class FakeMode: SessionMode {
        let name: String
        let log: Log
        /// 松键后一直做到被打断(可取消)
        let worksUntilInterrupted: Bool
        /// 模拟「开麦失败立即返回」(不等松键)
        let failsToStart: Bool
        /// 模拟不可打断的收尾(在途 GUI 动作做完才返回):等这个闸门打开
        let uncancellableWork: TestGate?
        init(_ name: String, log: Log, worksUntilInterrupted: Bool = false,
             failsToStart: Bool = false, uncancellableWork: TestGate? = nil) {
            self.name = name
            self.log = log
            self.worksUntilInterrupted = worksUntilInterrupted
            self.failsToStart = failsToStart
            self.uncancellableWork = uncancellableWork
        }
        func run(until release: ReleaseSignal) async {
            log.add("\(name):start", release: release)
            guard !failsToStart else { log.add("\(name):failed"); return }
            await release.wait()
            guard !Task.isCancelled else { log.add("\(name):cancelled"); return }
            log.add("\(name):released")
            if worksUntilInterrupted {
                let (never, continuation) = AsyncStream<Void>.makeStream()
                for await _ in never {}  // 取消时结束
                withExtendedLifetime(continuation) {}
            }
            if let gate = uncancellableWork { await Task { await gate.wait() }.value }
            log.add(Task.isCancelled ? "\(name):interrupted" : "\(name):done")
        }
    }

    /// 生命周期记录;每记一条叫醒在等的(`until`)
    @MainActor
    final class Log {
        private(set) var entries: [String] = []
        /// 各模式最近一次开始时拿到的松键信号(查松键有没有送到)
        private(set) var releases: [String: ReleaseSignal] = [:]
        private var waiters: [CheckedContinuation<Void, Never>] = []
        /// 每记一条另外通知(接进别的信号)
        var onAdd: (() -> Void)?

        func add(_ entry: String, release: ReleaseSignal? = nil) {
            if let release, let name = entry.split(separator: ":").first { releases[String(name)] = release }
            entries.append(entry)
            onAdd?()
            let ready = waiters
            waiters = []
            ready.forEach { $0.resume() }
        }

        /// 等到记录满足条件:每记一条重查一次,不看墙钟。带上限:实现退化时当场报红,而不是挂死
        /// (续体等待不响应取消,套件的 timeLimit 收不回来,兜不住)
        func until(_ condition: @escaping () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async {
            _ = await TestWaits.boundedOnMain(sourceLocation: sourceLocation) { await self.unboundedUntil(condition) }
        }

        private func unboundedUntil(_ condition: () -> Bool) async {
            while !condition() {
                await withCheckedContinuation { waiters.append($0) }
            }
        }
    }

    private func makeCoordinator(log: Log, agentWorksUntilInterrupted: Bool = false, agentUncancellable: TestGate? = nil,
                                 agentFailsToStart: Bool = false) -> SessionCoordinator {
        SessionCoordinator(
            dictation: FakeMode("dictation", log: log),
            agent: FakeMode("agent", log: log, worksUntilInterrupted: agentWorksUntilInterrupted,
                            failsToStart: agentFailsToStart, uncancellableWork: agentUncancellable))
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
        let c = makeCoordinator(log: log, agentWorksUntilInterrupted: true)
        c.press(.agent)
        c.release(.agent)
        await log.until { log.entries.contains("agent:released") }
        c.press(.dictation)
        await log.until { log.entries.contains("dictation:start") }
        #expect(log.entries == ["agent:start", "agent:released", "agent:interrupted", "dictation:start"])
        c.release(.dictation)
        await c.waitForIdle()
    }

    @Test("按住期间被抢占:旧会话以取消结束")
    func preemptWhileHolding() async {
        let log = Log()
        let c = makeCoordinator(log: log)
        c.press(.dictation)
        await log.until { log.entries.contains("dictation:start") }
        c.press(.agent)
        await log.until { log.entries.contains("agent:start") }
        #expect(log.entries == ["dictation:start", "dictation:cancelled", "agent:start"])
        c.release(.agent)
        await c.waitForIdle()
    }

    @Test("松键只认当前同种会话")
    func releaseRoutesByKind() async {
        let log = Log()
        let c = makeCoordinator(log: log)
        c.press(.agent)
        await log.until { log.entries.contains("agent:start") }
        c.release(.dictation)  // 不相干的松键:松键是同步转给当前会话的,没转就是没送到
        #expect(log.releases["agent"]?.isFired == false)
        c.release(.agent)
        await c.waitForIdle()
        #expect(log.entries.contains("agent:done"))
    }

    @Test("连按:被抢占的会话还没开始就永不开始;排队中就松开的那次提示重说")
    func rapidPresses() async {
        let log = Log()
        var missed = 0
        let c = makeCoordinator(log: log, agentWorksUntilInterrupted: true)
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
        let gate = TestGate()
        let c = makeCoordinator(log: log, agentUncancellable: gate)
        c.onMissedUtterance = { missed += 1 }
        c.press(.agent)
        c.release(.agent)
        await gate.waitUntilWaiting()  // 旧会话停在不可打断的收尾上
        c.press(.dictation)
        c.release(.dictation)
        await gate.open()
        await c.waitForIdle()
        #expect(!log.entries.contains("dictation:start"))
        #expect(missed == 1)
    }

    @Test("听写热键的松开不结束语音按钮那一场:松键信号当场没被触发")
    func hotkeyReleaseSkipsChatVoice() async {
        let log = Log()
        let c = makeCoordinator(log: log)
        var release: ReleaseSignal?
        c.runChatVoice({ signal in
            release = signal
            log.add("voice:start")
            await signal.wait()
        }, onEnded: {})
        await log.until { log.entries.contains("voice:start") }
        c.release(.dictation)
        #expect(release?.isFired == false)
        c.finishChatVoice()
        #expect(release?.isFired == true)
        await c.waitForIdle()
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
        await log.until { log.entries.contains("agent:start") }
        c.release(.agent)  // 不该收掉免提会话(松键同步转给当前会话)
        #expect(log.releases["agent"]?.isFired == false)
        c.toggleHandsFree()
        await c.waitForIdle()
        #expect(log.entries == ["agent:start", "agent:released", "agent:done"])
    }

    @Test("interrupt:打断当前会话")
    func explicitCancel() async {
        let log = Log()
        let c = makeCoordinator(log: log, agentWorksUntilInterrupted: true)
        c.press(.agent)
        c.release(.agent)
        await log.until { log.entries.contains("agent:released") }
        c.interrupt()
        await c.waitForIdle()
        #expect(log.entries.last == "agent:interrupted")
    }

    // MARK: - 工单 08:点按

    @Test("点按 = interrupt:有会话在跑 → 打断,不开新会话;空闲 → 什么都不发生")
    func tapInterrupts() async {
        let log = Log()
        let c = makeCoordinator(log: log, agentWorksUntilInterrupted: true)
        c.interrupt()                       // 空闲点按:无事
        await c.waitForIdle()
        #expect(log.entries.isEmpty)

        c.press(.agent)
        c.release(.agent)
        await log.until { log.entries.contains("agent:released") }
        c.interrupt()
        await c.waitForIdle()
        #expect(log.entries == ["agent:start", "agent:released", "agent:interrupted"])
    }

}

// MARK: - 忙闲与卡住(组装根据此占用 Esc)

extension SessionCoordinatorTests {
    @Test("会话忙闲通知:开始报 true、全部结束报 false;抢占接力期间不误报空闲")
    func activityChanges() async {
        let log = Log()
        let coordinator = makeCoordinator(log: log)
        var changes: [Bool] = []
        coordinator.onActivityChanged = { changes.append($0) }
        coordinator.press(.agent)
        await log.until { log.entries.contains("agent:start") }
        coordinator.press(.dictation)  // 抢占:旧的收尾、新的接上
        await log.until { log.entries.contains("dictation:start") }
        coordinator.release(.dictation)
        await coordinator.waitForIdle()
        #expect(changes == [true, false])
    }

    @Test("打断后卡住的判定:同一场还在才算;打断后马上开了新会话不算")
    func stuckOnlyForSameSession() async {
        let log = Log()
        let coordinator = makeCoordinator(log: log)
        coordinator.press(.agent)
        await log.until { log.entries.contains("agent:start") }
        let count = coordinator.sessionCount
        #expect(coordinator.isStuck(since: count))  // 打断前:同一场还在
        coordinator.interrupt()
        await coordinator.waitForIdle()
        #expect(!coordinator.isStuck(since: count))  // 已收尾
        coordinator.press(.agent)  // 马上重说
        await log.until { log.entries.filter { $0 == "agent:start" }.count == 2 }
        #expect(!coordinator.isStuck(since: count))  // 新会话,不算卡住
        coordinator.release(.agent)
        await coordinator.waitForIdle()
    }
}
