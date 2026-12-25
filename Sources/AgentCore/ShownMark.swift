import Foundation

// MARK: - 带到前面过的应用(ADR-0015 第 6 条)

/// open_app 把应用带到前面之后记一笔,之后对它动手要放行——否则先带到前面,打字按键就走真键盘、没有卡了。
/// 全机一份:跨轮次、跨派活都算(换一条执行器链不能把它忘了)。用户自己切去别的应用就清掉
public final class ShownMark: @unchecked Sendable {
    public enum Value: Sendable, Equatable {
        case app(pid: pid_t, name: String)
        /// 带到前面了但认不出是哪个进程:不带 ref 的动作一律要放行,直到下一次记
        case unknown
    }

    private let recentFront: @Sendable () -> pid_t?
    private let lock = NSLock()
    private var value: Value?
    /// 记的那一刻应用还没到前面:当时在前面的是谁(它还在前面不算用户切走了)
    private var before: pid_t?

    /// recentFront:Vela 以外最近在前台的应用(取不到 = nil,不据此清除)
    public init(recentFront: @escaping @Sendable () -> pid_t? = { nil }) {
        self.recentFront = recentFront
    }

    public func show(pid: pid_t, name: String) {
        let front = recentFront()
        lock.withLock {
            value = .app(pid: pid, name: name)
            before = front == pid ? nil : front
        }
    }

    public func showUnknown() {
        lock.withLock {
            value = .unknown
            before = nil
        }
    }

    /// 现在还算数的标记。读的时候顺带看用户切走了没有,不另起监听
    public func current() -> Value? {
        let front = recentFront()
        return lock.withLock {
            guard case .app(let pid, _) = value, let front else { return value }
            if front == pid {
                before = nil
            } else if front != before {
                value = nil
            }
            return value
        }
    }
}
