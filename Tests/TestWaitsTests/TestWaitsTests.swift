import Combine
import Foundation
import Testing
@testable import TestWaits

/// 共用的等待自己:等到、到上限、被取消三条路各走一遍。只走「出结论」那一层(不记失败)——
/// 记失败的那一层一调就把测试弄红,它的样子在提交说明里留了一笔人工核过的记录
@Suite("TestWaits:带上限的等待", .timeLimit(.minutes(1)))
struct TestWaitsTests {
    private let clock = ContinuousClock()

    @Test("等任务的结果:做完就拿到;不收尾的到上限就走,不等它")
    func valueOfTask() async {
        let quick = Task { 42 }
        let got = await TestWaits.valueVerdict(quick, within: .seconds(1))
        #expect(got.kind == .done)
        #expect(got.value == 42)

        let stuck = Task { await hang() }
        let started = clock.now
        #expect(await TestWaits.valueVerdict(stuck, within: .milliseconds(50)).kind == .timedOut)
        #expect(clock.now - started < .seconds(2))
    }

    @Test("测试被取消:等待立刻收,不等上限;取消赶在等待开始之前也一样")
    func cancelledRightAway() async {
        let stuck = Task { await hang() }
        let waiting = Task { await TestWaits.valueVerdict(stuck, within: .seconds(30)) }
        waiting.cancel()
        let started = clock.now
        #expect(await waiting.value.kind == .cancelled)
        #expect(clock.now - started < .seconds(2))
    }

    private struct Boom: Error {}

    @Test("会抛的任务:它抛什么就交回什么,不算到上限;一直不收尾的到上限")
    func thrownByTask() async {
        let failing = Task<Int, Error> { throw Boom() }
        #expect(await TestWaits.resultVerdict(failing, within: .seconds(1)).kind == .threw)
        #expect(await TestWaits.resultVerdict(Task<Int, Error> { 7 }, within: .seconds(1)).value == 7)
        #expect(await TestWaits.resultVerdict(Task<Int, Error> { try await hangThrowing() }, within: .milliseconds(50)).kind == .timedOut)
    }

    @Test("只等做完、结果不要:循环不收尾的到上限就走;做完的是 true")
    func finishedTask() async {
        let loop = Task<Never, Never> { await hangForever() }
        #expect(await TestWaits.finishedVerdict(loop, within: .milliseconds(50)).kind == .timedOut)
        #expect(await TestWaits.finishedVerdict(Task<Void, Error> {}, within: .seconds(1)).value == true)
    }

    @Test("包住一段不限时的等待")
    func boundedWait() async {
        #expect(await TestWaits.boundedVerdict(within: .seconds(1)) { 3 }.value == 3)
        #expect(await TestWaits.boundedVerdict(within: .milliseconds(50)) { await hang() }.kind == .timedOut)
    }

    @MainActor
    @Test("包住一段要在主线程上跑的等待:它确实在主线程上跑")
    func boundedOnMainActor() async {
        var trace: [String] = []
        let count = await TestWaits.boundedOnMainVerdict(within: .seconds(1)) {
            dispatchPrecondition(condition: .onQueue(.main))  // 不在主线程上就直接崩,测试红
            trace.append("主线程")
            return trace.count
        }
        #expect(count.value == 1)
        #expect(trace == ["主线程"])
    }

    @Test("等条件成立:已经成立立刻回;到上限还不成立")
    func untilCondition() async {
        #expect(await TestWaits.untilVerdict(within: .seconds(1), every: .milliseconds(10)) { true }.kind == .done)
        #expect(await TestWaits.untilVerdict(within: .milliseconds(80), every: .milliseconds(10)) { false }.kind == .timedOut)
    }

    @MainActor
    @Test("等主线程上的条件成立:中途成立也看得到")
    func untilOnMainActor() async {
        let flag = Flag()
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(40))
            flag.up = true
        }
        #expect(await TestWaits.untilOnMainVerdict(within: .seconds(2), every: .milliseconds(10)) { flag.up }.kind == .done)
    }

    @MainActor
    @Test("等发布者发出满足条件的值:订阅时的当前值不算、之后发的算;一直不发就到上限")
    func firstFromPublisher() async {
        let subject = CurrentValueSubject<Int, Never>(0)
        let feeding = Task { @MainActor in
            subject.send(1)
            try? await Task.sleep(for: .milliseconds(40))
            subject.send(5)
        }
        #expect(await TestWaits.firstVerdict(of: subject, where: { $0 >= 3 }, within: .seconds(2)).value == 5)
        _ = await feeding.value
        #expect(await TestWaits.firstVerdict(of: subject, where: { $0 >= 100 }, within: .milliseconds(80)).kind == .timedOut)
    }

    @MainActor
    @Test("等发布者:订阅时的当前值就满足条件,不等下一个值(结果先于续体到)")
    func firstFromCurrentValue() async {
        #expect(await TestWaits.firstVerdict(of: CurrentValueSubject<Int, Never>(5), where: { $0 >= 3 }, within: .seconds(1)).value == 5)
    }

    @MainActor
    @Test("等条件、等发布者时被取消:立刻收,不等上限")
    func cancelledWhileWaiting() async {
        let never: @Sendable () -> Bool = { false }
        let polling = Task { await TestWaits.untilVerdict(within: .seconds(30), every: .milliseconds(10), never) }
        polling.cancel()
        #expect(await polling.value.kind == .cancelled)

        let subject = CurrentValueSubject<Int, Never>(0)
        let watching = Task { @MainActor in
            await TestWaits.firstVerdict(of: subject, where: { $0 >= 100 }, within: .seconds(30))
        }
        watching.cancel()
        #expect(await watching.value.kind == .cancelled)
    }
}

/// 永远不收尾的等待(等一个没人来恢复的续体)
private func hang() async -> Int {
    await withCheckedContinuation { (_: CheckedContinuation<Int, Never>) in }
}

private func hangThrowing() async throws -> Int {
    try await withCheckedThrowingContinuation { (_: CheckedContinuation<Int, Error>) in }
}

private func hangForever() async -> Never {
    await withCheckedContinuation { (_: CheckedContinuation<Never, Never>) in }
}

@MainActor
private final class Flag {
    var up = false
}
