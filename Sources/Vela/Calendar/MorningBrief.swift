import Foundation
import Session

/// 晨报(ADR-0055):每天固定时刻一条系统通知,程序拼、不开模型——今天几件日程、几件待办到期;没事就不发。
/// Vela 运行着才发:到点靠墙上时间的闹钟;Mac 睡着错过的,醒来补最近一次(6 小时内),与定时同一个宽限
@MainActor
final class MorningBrief {
    static let prefix = "brief-"
    /// 上次发的是哪一天(yyyy-MM-dd):一天只发一次,重启也记得
    static let lastSentKey = "vela.brief.lastSent"
    /// 错过多久之内还补
    static let grace: TimeInterval = 6 * 3600
    /// 通知里日程、待办各最多列几条
    static let eventLimit = 4
    static let todoLimit = 3

    private let events: @MainActor (Date, Date) async -> [CalendarEvent]
    private let todos: any TodoStoring
    private let center: any ReminderCenter
    private let defaults: UserDefaults
    private let timer: any ScheduleTimer
    private let observeWake: Bool
    /// 睡眠醒来、时钟与时区变了就重看一遍;构造完才建(要引用自己)。测试传 `observeWake: false`,不挂系统的观察者
    private lazy var wakeSignals: ScheduleWakeSignals? = observeWake ? ScheduleWakeSignals { [weak self] in
        Task { @MainActor in await self?.refresh() }
    } : nil
    private let now: @MainActor () -> Date
    private let calendar: Calendar
    private let isEnabled: @MainActor () -> Bool
    private let time: @MainActor () -> (hour: Int, minute: Int)

    /// - Parameter observeWake: 睡眠醒来、时钟与时区变了就重看一遍(测试关掉,不挂系统的观察者)
    init(events: @escaping @MainActor (Date, Date) async -> [CalendarEvent], todos: any TodoStoring, center: any ReminderCenter,
         defaults: UserDefaults, timer: any ScheduleTimer, now: @escaping @MainActor () -> Date = Date.init, calendar: Calendar = .autoupdatingCurrent,
         isEnabled: @escaping @MainActor () -> Bool, time: @escaping @MainActor () -> (hour: Int, minute: Int), observeWake: Bool = true) {
        self.events = events
        self.todos = todos
        self.center = center
        self.defaults = defaults
        self.timer = timer
        self.now = now
        self.calendar = calendar
        self.isEnabled = isEnabled
        self.time = time
        self.observeWake = observeWake
        _ = wakeSignals
    }

    /// 启动、设置变了、到点、醒来都调:今天的还没发、过了时刻不到 6 小时就发,再把闹钟拨到下一次
    func refresh() async {
        guard isEnabled() else {
            timer.arm(at: nil) {}
            return
        }
        let moment = now()
        let today = calendar.startOfDay(for: moment)
        let fire = fireDate(on: today)
        let sentBefore = lastSentDay == dayText(today)
        if !sentBefore, let fire, moment >= fire, moment.timeIntervalSince(fire) <= Self.grace {
            // 先记「今天发过」再发:发的途中要等日程、等系统,那会儿进来的另一遍重看(醒来、改设置)就不会再发一遍
            defaults.set(dayText(today), forKey: Self.lastSentKey)
            await send(on: today)
        }
        let sentToday = lastSentDay == dayText(today)
        let next = sentToday || fire.map { moment >= $0 } == true
            ? calendar.date(byAdding: .day, value: 1, to: today) : today
        timer.arm(at: next.flatMap { fireDate(on: $0) }) { [weak self] in
            Task { @MainActor in await self?.refresh() }
        }
    }

    private var lastSentDay: String? { defaults.string(forKey: Self.lastSentKey) }

    private func fireDate(on day: Date) -> Date? {
        let parts = time()
        return calendar.date(bySettingHour: parts.hour, minute: parts.minute, second: 0, of: day)
    }

    private func dayText(_ day: Date) -> String { ScheduleDay(day, calendar: calendar).text }

    private func send(on today: Date) async {
        guard let tomorrow = calendar.date(byAdding: .day, value: 1, to: today) else { return }
        let dayEvents = await events(today, tomorrow)
        if let reminder = Self.compose(events: dayEvents, todos: todos.read().items, now: now(), calendar: calendar) {
            await center.post(reminder)
            DebugLog.write("晨报已发:\(reminder.subtitle)")
        }
    }

    /// 今天的晨报写什么:日程(全天的在前)、到期与过期的待办;两样都没有就不发(nil)
    static func compose(events: [CalendarEvent], todos: [TodoItem], now: Date, calendar: Calendar) -> Reminder? {
        let today = calendar.startOfDay(for: now)
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: today) ?? today
        let dayEvents = events.filter { $0.end > today && $0.start < tomorrow }
            .sorted { a, b in
                if a.allDay != b.allDay { return a.allDay }
                return a.start != b.start ? a.start < b.start : a.id < b.id
            }
        var lines = dayEvents.prefix(eventLimit).map { event -> String in
            let place = event.location.flatMap { $0.isEmpty ? nil : " \($0)" } ?? ""
            let head = event.allDay || event.start < today ? "全天 " : clock(event.start, calendar: calendar) + " "
            return head + String(event.title.prefix(24)) + place
        }
        if dayEvents.count > eventLimit { lines.append("…还有 \(dayEvents.count - eventLimit) 件日程") }
        let due = todos.filter { !$0.isDone && $0.due.map { calendar.startOfDay(for: $0) <= today } == true }
            .sorted { a, b in
                let aOver = TodoTools.overdue(a, now: now, calendar: calendar), bOver = TodoTools.overdue(b, now: now, calendar: calendar)
                if aOver != bOver { return aOver }
                return a.due != b.due ? (a.due ?? .distantFuture) < (b.due ?? .distantFuture) : a.id < b.id
            }
        lines += due.prefix(todoLimit).map { item in
            let over = TodoTools.overdue(item, now: now, calendar: calendar)
            return "待办 " + String(item.title.prefix(24)) + (over ? "(已过期)" : "")
        }
        if due.count > todoLimit { lines.append("…还有 \(due.count - todoLimit) 件待办到期") }
        guard !lines.isEmpty else { return nil }
        var counts: [String] = []
        if !dayEvents.isEmpty { counts.append("\(dayEvents.count) 件日程") }
        if !due.isEmpty { counts.append("\(due.count) 件待办到期") }
        return Reminder(identifier: prefix + ScheduleDay(today, calendar: calendar).text, title: "今天的安排",
                        subtitle: counts.joined(separator: " · "), body: lines.joined(separator: "\n"), category: "", fireAt: nil)
    }

    private static func clock(_ date: Date, calendar: Calendar) -> String {
        let parts = calendar.dateComponents([.hour, .minute], from: date)
        return String(format: "%02d:%02d", parts.hour ?? 0, parts.minute ?? 0)
    }
}
