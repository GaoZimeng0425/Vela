import Foundation
import ProcessRunner

/// 在一条自己的线程上跑一段取消不掉的同步活(读盘、解码),带总时限。
/// 不排共享的协作线程池(libdispatch 那张全进程共用、上限 64 个线程的池子,被原地等待占满时,
/// 排在上面的活一直轮不到——2026-12-29 全量门禁,几十个子进程同时被等退出),也不占协作线程:
/// 一条活一条自己的线程,读多久都行。
/// 到点由等的一方先走(`run` 抛 `TimedOut`),活还在那条线程上把剩下的跑完、结果丢弃;
/// 调用方被取消同样先走(`CancellationError`)。不给它加并发、队列、缓存:一次调用一条线程,跑完即散
public enum OwnThread {
    /// 到点活还没跑完:等的一方先走,不是活本身的错(活还在线程上跑)
    public struct TimedOut: Error, Equatable, Sendable, CustomStringConvertible {
        public let limit: Duration
        public var description: String { "等了 \(limit) 还没跑完" }
    }

    /// 在一条自己的线程上跑 `work`,最多等 `limit`;到点抛 `TimedOut`,调用方被取消抛 `CancellationError`——
    /// 两种情况下活都照跑、结果丢弃。进来前已经到点 / 已被取消的,活根本不起。
    /// 一次 `run` 只能有一个调用方等:`FirstOutcome.attach` 对重复 attach 会覆盖前一个续体,两个人等就一个都拿不到
    /// (这个帮手的调用方每回只有一个等待点)
    public static func run<T: Sendable>(within limit: Duration, _ work: @escaping @Sendable () -> T) async throws -> T {
        let outcome = FirstOutcome<T>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T, any Error>) in
                outcome.attach(continuation)
                guard !outcome.isSettled else { return } // 进来前已到点 / 已被取消:活不起
                // 一条起了名字、userInitiated 档的自己的线程(承接改动前读图线程的待遇;detachNewThread 设不了 name / QoS)
                let thread = Thread { outcome.settle(.success(work())) }
                thread.name = "vela.own-thread"
                thread.qualityOfService = .userInitiated
                thread.start()
                let timer = Task {
                    try? await Task.sleep(for: limit)
                    outcome.settle(.failure(TimedOut(limit: limit)))
                }
                outcome.cancelOnSettle(timer) // 先跑完 / 先被取消时,计时器不再空睡到到点
            }
        } onCancel: {
            outcome.settle(.failure(CancellationError()))
        }
    }
}
