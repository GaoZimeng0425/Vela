import AppKit
import CoreGraphics
import Foundation
import Session

/// 锁屏状态与解锁通知(ADR-0073 决定 11)。状态字段与两个通知苹果没写进文档,所以:
/// 读不出、没这个字段都按没锁算;解锁通知之外,再用几个有文档的系统通知补看一眼,免得漏了一次就一直排着
@MainActor
enum ScreenLockMonitor {
    private static var observers: [any NSObjectProtocol] = []

    nonisolated static func isLocked() -> Bool {
        isLocked(session: CGSessionCopyCurrentDictionary() as? [String: Any])
    }

    nonisolated static func isLocked(session: [String: Any]?) -> Bool {
        (session?["CGSSessionScreenIsLocked"] as? NSNumber)?.boolValue ?? false
    }

    /// 全机那一份屏幕占用登记:认锁屏,锁上、解开时叫订阅方看队列。监听跟着进程走,不撤
    static func occupancy() -> ScreenOccupancy {
        let occupancy = ScreenOccupancy(isLocked: { isLocked() })
        observeDistributed("com.apple.screenIsLocked") { occupancy.lockChanged() }
        observeDistributed("com.apple.screenIsUnlocked") { settleUnlock(occupancy) }
        for name in [NSWorkspace.sessionDidBecomeActiveNotification, NSWorkspace.screensDidWakeNotification,
                     NSWorkspace.didActivateApplicationNotification] {
            observe(NSWorkspace.shared.notificationCenter, name.rawValue) {
                if !isLocked() { occupancy.lockChanged() }
            }
        }
        return occupancy
    }

    /// 分布式通知在应用不在最前时默认压着不投,Vela 多数时候不在最前:要声明立刻投,块版监听设不了这一项
    private static func observeDistributed(_ name: String, _ action: @escaping @MainActor () -> Void) {
        let relay = LockNoticeRelay(action)
        DistributedNotificationCenter.default().addObserver(relay, selector: #selector(LockNoticeRelay.fire),
                                                            name: Notification.Name(name), object: nil,
                                                            suspensionBehavior: .deliverImmediately)
        observers.append(relay)
    }

    private static func observe(_ center: NotificationCenter, _ name: String, _ action: @escaping @MainActor () -> Void) {
        observers.append(center.addObserver(forName: Notification.Name(name), object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { action() }
        })
    }

    /// 通知到了、状态可能还没跟上:每秒再读一次,最多 5 次
    private static func settleUnlock(_ occupancy: ScreenOccupancy) {
        Task { @MainActor in
            for _ in 0..<5 where isLocked() {
                try? await Task.sleep(for: .seconds(1))
            }
            occupancy.lockChanged()
        }
    }
}

private final class LockNoticeRelay: NSObject {
    private let action: @MainActor () -> Void

    init(_ action: @escaping @MainActor () -> Void) {
        self.action = action
    }

    @objc func fire() {
        Task { @MainActor [action] in action() }
    }
}
