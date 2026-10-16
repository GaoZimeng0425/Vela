import Foundation

/// tap watchdog(ADR-0006:tap 被系统卸载后 ≤2s 自动重装)。
/// 纯决策逻辑:真实 source 以 1s 周期调 `poll()`,把 CGEventTap 的启用/有效状态
/// 通过 Hooks 喂进来;单测用假 Hooks 注入「人为失效信号」验证重装计数。
public final class TapWatchdog: @unchecked Sendable {
    /// 与真实 tap 交互的注入面。真实实现包 CGEventTapEnable / CFMachPortIsValid 等。
    public struct Hooks: Sendable {
        /// CFMachPortIsValid(port) — port 是否还活着(死了必须重建)。
        public var isTapValid: @Sendable () -> Bool
        /// CGEventTapIsEnabled(port) — port 活着但被禁用(超时/Secure Input)。
        public var isTapEnabled: @Sendable () -> Bool
        /// CGEventTapEnable(port, true);返回启用后是否真的 enabled。
        public var enableTap: @Sendable () -> Bool
        /// 重建 tap(旧 port 从 runloop 摘除并 invalidate,再走一次创建+挂载)。
        public var reinstallTap: @Sendable () -> Void

        public init(
            isTapValid: @escaping @Sendable () -> Bool,
            isTapEnabled: @escaping @Sendable () -> Bool,
            enableTap: @escaping @Sendable () -> Bool,
            reinstallTap: @escaping @Sendable () -> Void
        ) {
            self.isTapValid = isTapValid
            self.isTapEnabled = isTapEnabled
            self.enableTap = enableTap
            self.reinstallTap = reinstallTap
        }
    }

    public enum Action: Sendable, Equatable {
        case none
        case reenabled
        case reinstalled
    }

    private let hooks: Hooks
    private let lock = NSLock()
    private var _reinstallCount = 0
    private var _reenableCount = 0

    public init(hooks: Hooks) {
        self.hooks = hooks
    }

    /// 重装次数(暴露给测试/观测;spec 验收:人为失效信号注入后 +1)。
    public var reinstallCount: Int {
        lock.lock(); defer { lock.unlock() }
        return _reinstallCount
    }

    /// 重新启用次数(port 活着但被禁,CGEventTapEnable 即救回;不重建)。
    public var reenableCount: Int {
        lock.lock(); defer { lock.unlock() }
        return _reenableCount
    }

    /// 检查一轮并执行修复动作。
    public func poll() -> Action {
        // 1) port 失效(被系统卸载)→ 重建。
        if !hooks.isTapValid() {
            hooks.reinstallTap()
            lock.lock(); _reinstallCount += 1; lock.unlock()
            return .reinstalled
        }
        // 2) port 活着但被禁(慢回调超时 / Secure Input)→ 先试重新启用。
        if !hooks.isTapEnabled() {
            if hooks.enableTap() {
                lock.lock(); _reenableCount += 1; lock.unlock()
                return .reenabled
            }
            // 启不回来 = port 实际已坏 → 重建。
            hooks.reinstallTap()
            lock.lock(); _reinstallCount += 1; lock.unlock()
            return .reinstalled
        }
        return .none
    }
}
