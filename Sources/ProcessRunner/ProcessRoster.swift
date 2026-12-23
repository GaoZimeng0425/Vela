import Foundation
import Synchronization

/// 在跑的子进程的名册,给应用退出时收尾用:照名册把还在跑的整组终止,不留没人管的(ADR-0039)。
///
/// - 从起来那一刻在册,到命令自己跑完出册。跑完时还留着的子孙(`nohup … &` 放出去的服务)是故意留的,收尾不碰。
/// - 超时、被取消的不出册:终止信号发了,人不一定走了,而随后那一下强杀排在本进程里,应用这时退就发不出去。
///   走干净了的,下一次起命令时顺手清掉。
/// - 起进程与登记在同一把锁里:收尾要么看得见它,要么让它起不来,没有漏在中间的。
public final class ProcessRoster: Sendable {
    private struct State {
        var isClosed = false
        var nextID = 0
        var groups: [Int: ProcessGroup] = [:]
    }

    /// 强杀之后最多再等多久。信号发出去就算数,等只为返回时人已经不在
    private static let killSettle: Duration = .milliseconds(500)
    private static let pollInterval: TimeInterval = 0.01

    private let state = Mutex(State())

    public init() {}

    /// 起一个子进程、等它退出,最多 `timeout`(超时与取消同 `RunningProcess.output(within:)`)。
    /// 收尾开始之后:新的起不来,抛 `launchFailed`;在跑的被收掉,抛 `CancellationError`(不当成它自己跑完的)
    public func output(within timeout: Duration, of start: () throws -> SystemProcess) async throws -> ProcessOutput {
        let (id, process) = try launch(start)
        let output = try await process.output(within: timeout)
        guard checkOut(id) else { throw CancellationError() }
        return output
    }

    /// 收尾:从此不让新的起来;在册的整组 SIGTERM,最多等 `grace`,还在的整组 SIGKILL,走干净才返回。没有在跑的立刻返回。
    /// 堵住调用它的线程,只在应用要退时用。收不到的:命令自己另立进程组(setsid、setpgrp)的子孙
    public func terminateAll(grace: Duration) {
        let groups = state.withLock { state in
            state.isClosed = true
            return Array(state.groups.values)
        }
        groups.forEach { $0.signal(SIGTERM) }
        guard !Self.waitUntilGone(groups, within: grace) else { return }
        groups.forEach { $0.signal(SIGKILL) }
        _ = Self.waitUntilGone(groups, within: Self.killSettle)
    }

    private func launch(_ start: () throws -> SystemProcess) throws -> (id: Int, process: SystemProcess) {
        try state.withLock { state in
            guard !state.isClosed else { throw ProcessRunError.launchFailed("Vela 正在退出,不再起新命令") }
            state.groups = state.groups.filter(\.value.isAlive)
            let process = try start()
            let id = state.nextID
            state.nextID += 1
            state.groups[id] = process.group
            return (id, process)
        }
    }

    /// 跑完出册;收尾已经开始的返回 false
    private func checkOut(_ id: Int) -> Bool {
        state.withLock { state in
            state.groups[id] = nil
            return !state.isClosed
        }
    }

    private static func waitUntilGone(_ groups: [ProcessGroup], within limit: Duration) -> Bool {
        let deadline = ContinuousClock.now + limit
        while groups.contains(where: \.isAlive) {
            guard ContinuousClock.now < deadline else { return false }
            Thread.sleep(forTimeInterval: pollInterval)
        }
        return true
    }
}
