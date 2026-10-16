import Foundation
import Testing
@testable import HotkeyCenter

/// tap watchdog 单测(spec 验收:人为失效信号注入后重装调用计数 +1)。
/// Hooks 全部用假实现注入,不碰真 CGEventTap。
struct TapWatchdogTests {
    /// 可编排的假 tap:记录动作、按脚本返回状态。
    final class FakeTap: @unchecked Sendable, CustomStringConvertible {
        enum Call: String, Equatable { case enable, reinstall }
        private let lock = NSLock()
        private var _calls: [Call] = []
        private var _valid = true
        private var _enabled = true
        /// enable 钩子是否能救回(默认能;false = 模拟 port 已坏)。
        var enableRestores = true

        var calls: [Call] { lock.withLock { _calls } }
        var description: String { "FakeTap(calls=\(calls))" }

        func invalidate() { lock.withLock { _valid = false; _enabled = false } }
        func disable() { lock.withLock { _enabled = false } }

        var hooks: TapWatchdog.Hooks {
            .init(
                isTapValid: { [unowned self] in
                    self.lock.withLock { self._valid }
                },
                isTapEnabled: { [unowned self] in
                    self.lock.withLock { self._enabled }
                },
                enableTap: { [unowned self] in
                    self.record(.enable)
                    let restored = self.lock.withLock { () -> Bool in
                        guard self.enableRestores else { return false }
                        self._enabled = true
                        return true
                    }
                    return restored
                },
                reinstallTap: { [unowned self] in
                    self.record(.reinstall)
                    self.lock.withLock {
                        self._valid = true
                        self._enabled = true
                    }
                }
            )
        }

        private func record(_ call: Call) {
            lock.withLock { _calls.append(call) }
        }
    }

    @Test func healthyTapIsLeftAlone() {
        let tap = FakeTap()
        let watchdog = TapWatchdog(hooks: tap.hooks)
        #expect(watchdog.poll() == .none)
        #expect(watchdog.reinstallCount == 0)
        #expect(watchdog.reenableCount == 0)
        #expect(tap.calls.isEmpty)
    }

    @Test func disabledButValidTapIsReenabledWithoutReinstall() {
        let tap = FakeTap()
        tap.disable()
        let watchdog = TapWatchdog(hooks: tap.hooks)
        #expect(watchdog.poll() == .reenabled)
        #expect(watchdog.reinstallCount == 0)
        #expect(watchdog.reenableCount == 1)
        #expect(tap.calls == [.enable])
        // 救回之后下一轮不再动作
        #expect(watchdog.poll() == .none)
    }

    @Test func invalidatedTapIsReinstalledExactlyOnce() {
        let tap = FakeTap()
        tap.invalidate() // 人为失效信号(等价于人为 CGEventTapEnable(false)/port 失效)
        let watchdog = TapWatchdog(hooks: tap.hooks)
        #expect(watchdog.poll() == .reinstalled)
        #expect(watchdog.reinstallCount == 1) // spec 验收:+1
        #expect(tap.calls == [.reinstall])
        // 重装修好后恢复健康
        #expect(watchdog.poll() == .none)
        #expect(watchdog.reinstallCount == 1)
    }

    @Test func enableFailureEscalatesToReinstall() {
        let tap = FakeTap()
        tap.disable()
        tap.enableRestores = false // enable 钩子救不回来
        let watchdog = TapWatchdog(hooks: tap.hooks)
        #expect(watchdog.poll() == .reinstalled)
        #expect(watchdog.reinstallCount == 1)
        #expect(watchdog.reenableCount == 0)
        #expect(tap.calls == [.enable, .reinstall])
    }

    @Test func reinstallCountAccumulatesAcrossFailures() {
        let tap = FakeTap()
        let watchdog = TapWatchdog(hooks: tap.hooks)
        tap.invalidate()
        _ = watchdog.poll()
        tap.invalidate()
        _ = watchdog.poll()
        tap.disable()
        tap.enableRestores = false
        _ = watchdog.poll()
        #expect(watchdog.reinstallCount == 3)
    }
}

/// 权限路径:AXIsProcessTrusted == false 时构造抛错且带指引(不静默)。
/// 用注入的 isTrusted 钩子,单测进程不需要真权限。
struct EventTapHotkeySourceTests {
    @Test func initThrowsWithGuidanceWhenUntrusted() {
        #expect(throws: HotkeyError.self) {
            _ = try EventTapHotkeySource(isTrusted: { false })
        }
        // 指引必须在错误文案里(不静默)
        let error = HotkeyError.accessibilityNotTrusted
        #expect(String(describing: error).contains("辅助功能"))
        #expect(String(describing: error).contains("系统设置"))
    }
}
