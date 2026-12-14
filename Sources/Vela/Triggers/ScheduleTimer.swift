import AppKit
import Foundation

/// 定时源的闹钟:拨到某个时刻,到了调一次;再拨就替换上一次,拨 nil 就撤掉。测试换成手拨的假闹钟。
@MainActor
protocol ScheduleTimer: AnyObject {
    func arm(at date: Date?, fire: @escaping @MainActor () -> Void)
}

/// 按墙上时间走的闹钟(DispatchSourceTimer + wallDeadline):睡眠中过了时刻,醒来就到点;
/// 改了系统时间也按新时间算。醒来与时钟、时区变化另由 `ScheduleWakeSignals` 叫定时源重看一遍兜底。
@MainActor
final class WallClockTimer: ScheduleTimer {
    private var source: DispatchSourceTimer?

    func arm(at date: Date?, fire: @escaping @MainActor () -> Void) {
        source?.cancel()
        source = nil
        guard let date else { return }
        let seconds = date.timeIntervalSince1970
        let whole = seconds.rounded(.down)
        let spec = timespec(tv_sec: Int(whole), tv_nsec: Int((seconds - whole) * 1_000_000_000))
        let timer = DispatchSource.makeTimerSource(queue: .main)
        // 已过的时刻一律按「现在」拨:墙上时间 0(1970-01-01)在 dispatch 里不会到点(实测),别的过去时刻才立即到
        let deadline = date <= Date() ? DispatchWallTime.now() : DispatchWallTime(timespec: spec)
        timer.schedule(wallDeadline: deadline, leeway: .milliseconds(500))
        timer.setEventHandler { MainActor.assumeIsolated { fire() } }
        timer.resume()
        source = timer
    }
}

/// 睡眠醒来、系统时钟改了、时区变了:叫定时源重看一遍(墙上时间的闹钟在这几种情况下未必按新时间准点到)
@MainActor
final class ScheduleWakeSignals {
    private var tokens: [(NotificationCenter, NSObjectProtocol)] = []

    init(onChange: @escaping @MainActor () -> Void) {
        let workspace = NSWorkspace.shared.notificationCenter
        let local = NotificationCenter.default
        let pairs: [(NotificationCenter, Notification.Name)] = [
            (workspace, NSWorkspace.didWakeNotification),
            (local, .NSSystemClockDidChange),
            (local, .NSSystemTimeZoneDidChange),
        ]
        tokens = pairs.map { center, name in
            (center, center.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { onChange() }
            })
        }
    }

    func stop() {
        for (center, token) in tokens { center.removeObserver(token) }
        tokens = []
    }

    isolated deinit {
        stop()
    }
}
