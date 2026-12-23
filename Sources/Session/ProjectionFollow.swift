import Foundation
import SessionCore

/// 跟着一场会话的某几个投影:它们一变,就在主线程上调一次 `onChange`(ADR-0033 第 11.3 节:界面只从投影与收件口
/// 通知取更新)。监听在登记处的锁内跑,只占一个记号;连着来的变更并成一次,读投影与改界面都回到主线程做。
/// 晚订阅的不怕漏:回调里读的是投影的当前状态
@MainActor
final class ProjectionFollow {
    private let gate = RefreshGate()
    private var registration: SessionStoreRegistration?

    init(registry: SessionProjectionRegistry, session: SessionLog, keys: Set<String>,
         onChange: @escaping @MainActor @Sendable () -> Void) {
        registration = registry.onChanged { [gate] log, key, _, _ in
            guard log === session, keys.contains(key) else { return }
            gate.schedule(onChange)
        }
    }

    deinit {
        registration?.cancel()
    }

    /// 不再跟
    func cancel() {
        registration?.cancel()
        registration = nil
    }
}

/// 把线程上来的「投影变了」并成主线程上的一次回调
private final class RefreshGate: Sendable {
    private let lock = NSLock()
    private nonisolated(unsafe) var scheduled = false

    func schedule(_ refresh: @escaping @MainActor @Sendable () -> Void) {
        let first = lock.withLock {
            defer { scheduled = true }
            return !scheduled
        }
        guard first else { return }
        Task { @MainActor in
            // 先让出记号再回调:回调途中又来的变更会再排一次
            lock.withLock { scheduled = false }
            refresh()
        }
    }
}
