import Combine
import Foundation
import Synchronization
import Testing

/// 各测试包共用的等待(2026-12-18 用户定:逐处换掉会挂住的等待)。每一种都带上限,测试被取消时立刻返回;
/// 到上限算一条失败,记在调用处那一行,交回 nil / false,不再等下去。
///
/// 为什么等待自己得带上限:套件的 timeLimit 到点只是取消测试这个任务;而 `await task.value`、等一个不来的续体、
/// 等发布者发值都不响应取消,timeLimit 收不回来——实现一退化,测试就挂住而不是报红。
///
/// 怎么等:先到者定结果(照 `ProcessRunner/BoundedWait.swift` 的 `FirstOutcome`):结果、上限、取消三者谁先到谁算,不轮询;
/// 等结果的那个子任务不入组——组退出前要等全部子任务,它不收尾,上限就形同虚设。
/// 只有 `until`(等一个同步的条件成立)是隔一会儿看一眼:条件不发事件,没处可挂。
///
/// 只在测试自己的任务里调。被测那一方(或替身)停在某个卡点上、由测试放行的,那个卡点不要包进来:
/// 场景常要「先取消它、再开闸」,包了的话取消会被记成一条失败,卡点也会跟着取消自己放开
/// (2026-12-18 实测:取选区的替身停在闸门上,测试先取消再开闸,包了必红)
///
/// 只在测试里用,不进产品;放在 `Tests/TestWaits/` 下,各测试包依赖它
public enum TestWaits {
    /// 等会抛的任务时到上限了,抛这个;任务自己抛的照旧抛原来的
    public struct TimedOut: Error, CustomStringConvertible, Sendable {
        public let limit: Duration
        public var description: String { "等了 \(limit) 还没出结果" }
    }

    /// 没特别说明时的上限
    public static let standardLimit: Duration = .seconds(60)

    /// 这段同步代码自己占了多少处理器时间。查「算法没有退化成平方」用它,不用墙钟:机器忙、线程排不上队时墙钟会变长,这个不会
    public static func cpuTime(_ body: () throws -> Void) rethrows -> Duration {
        let started = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        try body()
        return .nanoseconds(Int64(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - started))
    }

    // MARK: - 等任务

    /// 等不抛的任务的结果。到上限或测试被取消:记一条失败、取消那个任务、交回 nil
    /// (随后的 `#expect(await TestWaits.value(x) == …)` 多半再记一条:同一行两条失败,同一回事)
    public static func value<Success: Sendable>(_ task: Task<Success, Never>, within limit: Duration = standardLimit,
                                                sourceLocation: SourceLocation = #_sourceLocation) async -> Success? {
        let verdict = await valueVerdict(task, within: limit)
        report(verdict, awaiting: "任务的结果", within: limit, sourceLocation: sourceLocation)
        if verdict.kind == .done { return verdict.value }
        task.cancel()
        return nil
    }

    /// 等会抛的任务的结果:任务抛什么就抛什么。到上限抛 `TimedOut` 并取消那个任务;测试被取消时同样取消它、抛 `CancellationError`
    public static func result<Success: Sendable>(_ task: Task<Success, Error>, within limit: Duration = standardLimit,
                                                 sourceLocation: SourceLocation = #_sourceLocation) async throws -> Success {
        let verdict = await resultVerdict(task, within: limit)
        switch verdict {
        case .done(let value): return value
        case .threw(let error): throw error
        case .timedOut:
            task.cancel()
            throw TimedOut(limit: limit)
        case .cancelled:
            task.cancel()
            throw CancellationError()
        }
    }

    /// 等任务做完,结果不要:做完了 true;到上限或测试被取消 false(记一条失败、取消那个任务)
    public static func finished<Success: Sendable, Failure: Error>(_ task: Task<Success, Failure>, within limit: Duration = standardLimit,
                                                                   sourceLocation: SourceLocation = #_sourceLocation) async -> Bool {
        let verdict = await finishedVerdict(task, within: limit)
        report(verdict, awaiting: "任务做完", within: limit, sourceLocation: sourceLocation)
        if verdict.kind == .done { return true }
        task.cancel()
        return false
    }

    // MARK: - 等一段异步等待(给各测试包自己的等待辅助用)

    /// 把原来不限时的等待包进来:等它出结果,最多 `limit`;到上限或测试被取消:记一条失败、交回 nil。
    /// 那段等待留在它的子任务里不再等(它可能永远不收尾——所以不走任务组)。
    /// 那段等待要读主线程上的状态(界面替身之类)时用 `boundedOnMain`:这里的子任务不在主线程上
    public static func bounded<Value: Sendable>(within limit: Duration = standardLimit, sourceLocation: SourceLocation = #_sourceLocation,
                                                _ wait: @escaping () async -> Value) async -> Value? {
        let verdict = await boundedVerdict(within: limit, wait)
        report(verdict, awaiting: "结果", within: limit, sourceLocation: sourceLocation)
        return verdict.value
    }

    /// 同 `bounded`,等待要在主线程上跑的(读界面上替身的状态之类):子任务也在主线程上
    @MainActor
    public static func boundedOnMain<Value: Sendable>(within limit: Duration = standardLimit, sourceLocation: SourceLocation = #_sourceLocation,
                                                      _ wait: @escaping @MainActor () async -> Value) async -> Value? {
        let verdict = await boundedOnMainVerdict(within: limit, wait)
        report(verdict, awaiting: "结果", within: limit, sourceLocation: sourceLocation)
        return verdict.value
    }

    // MARK: - 等条件成立

    /// 等一个同步的条件成立:隔 `every` 看一眼,最多 `limit`。成立 true;到上限或测试被取消 false(记一条失败)
    public static func until(within limit: Duration = standardLimit, every step: Duration = .milliseconds(10),
                             sourceLocation: SourceLocation = #_sourceLocation, _ condition: () -> Bool) async -> Bool {
        let verdict = await untilVerdict(within: limit, every: step, condition)
        report(verdict, awaiting: "条件成立", within: limit, sourceLocation: sourceLocation)
        return verdict.kind == .done
    }

    /// 同 `until`,条件要读主线程上的状态
    @MainActor
    public static func untilOnMain(within limit: Duration = standardLimit, every step: Duration = .milliseconds(10),
                                   sourceLocation: SourceLocation = #_sourceLocation, _ condition: @MainActor () -> Bool) async -> Bool {
        let verdict = await untilOnMainVerdict(within: limit, every: step, condition)
        report(verdict, awaiting: "条件成立", within: limit, sourceLocation: sourceLocation)
        return verdict.kind == .done
    }

    // MARK: - 等发布者

    /// 等发布者发出满足条件的值:订阅时先收到当前值,之后每变一次收一次。只喂在主线程发值的发布者
    /// (`@Published` 的投影等)——回调里直接定结果,不看线程。到上限或测试被取消:记一条失败、交回 nil
    @MainActor
    public static func first<P: Publisher>(of publisher: P, where condition: @escaping (P.Output) -> Bool, within limit: Duration = standardLimit,
                                           sourceLocation: SourceLocation = #_sourceLocation) async -> P.Output?
        where P.Failure == Never, P.Output: Sendable {
        let verdict = await firstVerdict(of: publisher, where: condition, within: limit)
        report(verdict, awaiting: "满足条件的值", within: limit, sourceLocation: sourceLocation)
        return verdict.value
    }

    // MARK: - 只出结论、不记失败(测试自己验这里;上面各个包一层,负责记失败)

    /// 一次等待怎么收的场
    enum Verdict<Value: Sendable> {
        case done(Value)
        case threw(any Error)
        case timedOut
        case cancelled

        var kind: Kind {
            switch self {
            case .done: .done
            case .threw: .threw
            case .timedOut: .timedOut
            case .cancelled: .cancelled
            }
        }

        var value: Value? {
            if case .done(let value) = self { return value }
            return nil
        }
    }

    enum Kind: Equatable, Sendable { case done, threw, timedOut, cancelled }

    static func valueVerdict<Success: Sendable>(_ task: Task<Success, Never>, within limit: Duration) async -> Verdict<Success> {
        let outcome = Outcome<Success>()
        Task { outcome.settle(.done(await task.value)) }
        return await finish(outcome, within: limit)
    }

    static func resultVerdict<Success: Sendable>(_ task: Task<Success, Error>, within limit: Duration) async -> Verdict<Success> {
        let outcome = Outcome<Success>()
        Task {
            do { outcome.settle(.done(try await task.value)) } catch { outcome.settle(.threw(error)) }
        }
        return await finish(outcome, within: limit)
    }

    static func finishedVerdict<Success: Sendable, Failure: Error>(_ task: Task<Success, Failure>, within limit: Duration) async -> Verdict<Bool> {
        let outcome = Outcome<Bool>()
        Task {
            _ = await task.result
            outcome.settle(.done(true))
        }
        return await finish(outcome, within: limit)
    }

    static func boundedVerdict<Value: Sendable>(within limit: Duration, _ wait: @escaping () async -> Value) async -> Verdict<Value> {
        let body = Carried(wait)
        let outcome = Outcome<Value>()
        Task { outcome.settle(.done(await body.run())) }
        return await finish(outcome, within: limit)
    }

    @MainActor
    static func boundedOnMainVerdict<Value: Sendable>(within limit: Duration, _ wait: @escaping @MainActor () async -> Value) async -> Verdict<Value> {
        let body = MainActorCarried(wait)
        let outcome = Outcome<Value>()
        Task { @MainActor in outcome.settle(.done(await body.run())) }
        return await finish(outcome, within: limit)
    }

    static func untilVerdict(within limit: Duration, every step: Duration, _ condition: () -> Bool) async -> Verdict<Bool> {
        let clock = ContinuousClock()
        let deadline = clock.now + limit
        while !condition() {
            if Task.isCancelled { return .cancelled }
            let left = deadline - clock.now
            if left <= .zero { return .timedOut }
            do { try await Task.sleep(for: min(step, left)) } catch { return .cancelled }
        }
        return .done(true)
    }

    /// 同上,循环留在主线程上(条件要读主线程上的状态;await 之后也回到主线程再看)
    @MainActor
    static func untilOnMainVerdict(within limit: Duration, every step: Duration, _ condition: @MainActor () -> Bool) async -> Verdict<Bool> {
        let clock = ContinuousClock()
        let deadline = clock.now + limit
        while !condition() {
            if Task.isCancelled { return .cancelled }
            let left = deadline - clock.now
            if left <= .zero { return .timedOut }
            do { try await Task.sleep(for: min(step, left)) } catch { return .cancelled }
        }
        return .done(true)
    }

    @MainActor
    static func firstVerdict<P: Publisher>(of publisher: P, where condition: @escaping (P.Output) -> Bool, within limit: Duration) async -> Verdict<P.Output>
        where P.Failure == Never, P.Output: Sendable {
        let outcome = Outcome<P.Output>()
        let watch = publisher.sink { value in if condition(value) { outcome.settle(.done(value)) } }
        defer { watch.cancel() }
        return await finish(outcome, within: limit)
    }

    /// 到上限、被取消:记在调用处那一行。在测试自己的任务里记——取消回调那一头不一定带着当前测试。
    /// 被取消也记一条:套件的时限到了,框架只报「超时」,记下这一条才知道卡在哪个等待上
    private static func report<Value: Sendable>(_ verdict: Verdict<Value>, awaiting what: String, within limit: Duration,
                                                sourceLocation: SourceLocation) {
        switch verdict {
        case .timedOut: Issue.record("等了 \(limit) 还没等到\(what)", sourceLocation: sourceLocation)
        case .cancelled: Issue.record("等待被取消(多半是超过了套件时限),不再等\(what)", sourceLocation: sourceLocation)
        case .done, .threw: break
        }
    }

    /// 公共的收尾:把续体交给「先到者」,挂上限计时;测试被取消时立刻收。结果、上限、取消谁先到谁算
    private static func finish<Value: Sendable>(_ outcome: Outcome<Value>, within limit: Duration) async -> Verdict<Value> {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Verdict<Value>, Never>) in
                outcome.attach(continuation)
                guard !outcome.isSettled else { return } // 进来前已被取消
                let timer = Task {
                    do { try await Task.sleep(for: limit) } catch { return } // 已经有人定了结果,计时器被取消
                    outcome.settle(.timedOut)
                }
                outcome.cancelOnSettle(timer) // 先等到结果 / 先被取消时,计时器不再空睡到上限
            }
        } onCancel: {
            outcome.settle(.cancelled)
        }
    }
}

/// 先到者定结果(照 `ProcessRunner/BoundedWait.swift` 的 `FirstOutcome`,这里是只供测试用的版本)。
/// 结果可能早于续体到(进来前已被取消、子任务先一步收尾),也可能晚于
final class Outcome<Value: Sendable>: Sendable {
    private struct State {
        var continuation: CheckedContinuation<TestWaits.Verdict<Value>, Never>?
        var verdict: TestWaits.Verdict<Value>?
        var timer: Task<Void, Never>?
    }

    private let state = Mutex(State())

    var isSettled: Bool {
        state.withLock { $0.verdict != nil }
    }

    func attach(_ continuation: CheckedContinuation<TestWaits.Verdict<Value>, Never>) {
        let early = state.withLock { state -> TestWaits.Verdict<Value>? in
            if state.verdict == nil { state.continuation = continuation }
            return state.verdict
        }
        if let early { continuation.resume(returning: early) }
    }

    /// 结果一定下来就取消 `task`(已定则立即取消)
    func cancelOnSettle(_ task: Task<Void, Never>) {
        let settled = state.withLock { state -> Bool in
            if state.verdict == nil { state.timer = task }
            return state.verdict != nil
        }
        if settled { task.cancel() }
    }

    /// 第一个结果生效并返回 true;之后的不算,返回 false
    @discardableResult
    func settle(_ verdict: TestWaits.Verdict<Value>) -> Bool {
        let won: (continuation: CheckedContinuation<TestWaits.Verdict<Value>, Never>?, timer: Task<Void, Never>?)? = state.withLock { state in
            guard state.verdict == nil else { return nil }
            state.verdict = verdict
            defer {
                state.continuation = nil
                state.timer = nil
            }
            return (state.continuation, state.timer)
        }
        guard let (continuation, timer) = won else { return false }
        continuation?.resume(returning: verdict)
        timer?.cancel()
        return true
    }
}

/// 把调用方给的等待带进子任务:等待里常捕获测试替身,它们多半不讲 Sendable,这里替它担下来
/// (测试里一段等待只有一个子任务在跑)
private final class Carried<Value>: @unchecked Sendable {
    let run: () async -> Value
    init(_ run: @escaping () async -> Value) { self.run = run }
}

/// 同上,等待要在主线程上跑的
private final class MainActorCarried<Value>: @unchecked Sendable {
    let run: @MainActor () async -> Value
    init(_ run: @escaping @MainActor () async -> Value) { self.run = run }
}
