import Foundation

// MARK: - 带到前面过的应用(ADR-0015 第 6 条)

/// open_app 把应用带到前面之后记一笔,之后对它动手要放行——否则先带到前面,打字按键就走真键盘、没有卡了。
/// 全机一份:跨轮次、跨派活都算(换一条执行器链不能把它忘了)。记下的是一组,后一次只往里加、不覆盖
/// (否则再带一次别的就把前一个洗掉了);用户自己切去组外的应用才整组清掉
public final class ShownMark: @unchecked Sendable {
    public struct Value: Sendable, Equatable {
        /// 带到前面过的应用:进程 → 名字(收编来的没有名字,门控用落点的)
        public var apps: [pid_t: String] = [:]
        /// 有一个带到前面了但认不出是哪个进程:只有落在此刻前台上的动作要放行
        public var unknown = false

        public init(apps: [pid_t: String] = [:], unknown: Bool = false) {
            self.apps = apps
            self.unknown = unknown
        }
    }

    private let recentFront: @Sendable () -> pid_t?
    private let lock = NSLock()
    private var value = Value()
    /// 记的那一刻应用还没到前面:当时在前面的是谁(它还在前面不算用户切走了)
    private var before: pid_t?
    /// 记「认不出」的那一刻在前面的是谁:换成别的就把换上来的当成它
    private var unknownFront: pid_t?

    /// recentFront:Vela 以外最近在前台的应用(取不到 = nil,不据此清除)
    public init(recentFront: @escaping @Sendable () -> pid_t? = { nil }) {
        self.recentFront = recentFront
    }

    public func show(pid: pid_t, name: String) {
        let front = recentFront()
        lock.withLock {
            value.apps[pid] = name
            before = front == pid ? nil : front
        }
    }

    public func showUnknown() {
        let front = recentFront()
        lock.withLock {
            value.unknown = true
            unknownFront = front
        }
    }

    /// 认不出带到前面的是谁时,pid 有没有可能就是它:只有它此刻在前台才算。哪一边取不到都算可能
    public func mayBeShown(_ pid: pid_t?) -> Bool {
        guard let pid, let front = recentFront() else { return true }
        return pid == front
    }

    /// 现在还算数的标记(没有 = nil)。读的时候顺带看前台换了没有,不另起监听
    public func current() -> Value? {
        let front = recentFront()
        return lock.withLock {
            if let front { follow(front) }
            return value == Value() ? nil : value
        }
    }

    private func follow(_ front: pid_t) {
        if value.apps[front] != nil {
            before = nil
        } else if front == before || (value.unknown && front == unknownFront) {
            return
        } else if value.unknown {
            // 换上来的可能是慢半拍的那个应用,也可能是用户自己切的:按前者算
            value.apps[front] = ""
            value.unknown = false
        } else {
            value = Value()
            before = nil
        }
    }
}
