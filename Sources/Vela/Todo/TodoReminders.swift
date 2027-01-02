import Foundation
import Session
import UserNotifications

/// 到点提醒怎么排(ADR-0054):纯函数——账、几点提醒只有日期的、现在 → 该排的几条
enum TodoReminderPlanner {
    /// 待办提醒的标识前缀(`todo-<编号>`);别的出声(以后的晨报、盯着的事)各用各的前缀
    static let prefix = "todo-"
    /// 带时刻的到期的类别(通知上:完成、推迟 1 小时)
    static let timedCategory = "todo-due"
    /// 只有日期的到期的类别(通知上:完成、推迟到明天)
    static let allDayCategory = "todo-day"
    /// 提前的那一条的类别(通知上只有「完成」:这时候还没到期,没有「推迟」可言)
    static let earlyCategory = "todo-early"
    /// 提前的那一条的标识后缀(`todo-<编号>-early`)
    static let earlySuffix = "-early"
    /// 最多提前几分钟(一周)
    static let maxRemindBefore = 7 * 24 * 60
    static let completeAction = "complete"
    static let snoozeAction = "snooze"

    /// 开工时登记的两个类别:同一个动作名,按钮文字与图标不同(苹果规范:每个按钮配一个认得出的系统图标)
    static var categories: Set<UNNotificationCategory> {
        [category(timedCategory, snoozeTitle: "推迟 1 小时", snoozeIcon: "clock.arrow.circlepath"),
         category(allDayCategory, snoozeTitle: "推迟到明天", snoozeIcon: "calendar.badge.clock"),
         UNNotificationCategory(identifier: earlyCategory, actions: [complete], intentIdentifiers: [], options: [])]
    }

    private static var complete: UNNotificationAction {
        UNNotificationAction(identifier: completeAction, title: "完成", options: [],
                             icon: UNNotificationActionIcon(systemImageName: "checkmark"))
    }

    private static func category(_ identifier: String, snoozeTitle: String, snoozeIcon: String) -> UNNotificationCategory {
        UNNotificationCategory(identifier: identifier, actions: [
            complete,
            UNNotificationAction(identifier: snoozeAction, title: snoozeTitle, options: [],
                                 icon: UNNotificationActionIcon(systemImageName: snoozeIcon)),
        ], intentIdentifiers: [], options: [])
    }

    /// 一条待办几点提醒:没有到期 nil;带时刻的按时刻;只有日期的按那天的 `allDayTime`
    static func fireAt(for item: TodoItem, allDayTime: (hour: Int, minute: Int), calendar: Calendar) -> Date? {
        guard let due = item.due else { return nil }
        if item.dueHasTime { return due }
        return calendar.date(bySettingHour: allDayTime.hour, minute: allDayTime.minute, second: 0, of: due)
    }

    /// 该排的几条:没做完、有到期、提醒时刻还在将来的。已经过期的不排——一打开提醒不该被一串过期通知轰炸。
    /// 定了「提前 N 分钟」的多排一条提前的,到点那条照排
    static func plan(_ book: TodoBook, allDayTime: (hour: Int, minute: Int), now: Date, calendar: Calendar) -> [Reminder] {
        book.items.flatMap { item -> [Reminder] in
            guard !item.isDone, let due = item.due,
                  let fireAt = fireAt(for: item, allDayTime: allDayTime, calendar: calendar) else { return [] }
            var reminders: [Reminder] = []
            if let minutes = item.remindBefore {
                let early = fireAt.addingTimeInterval(-TimeInterval(minutes * 60))
                if early > now {
                    reminders.append(Reminder(identifier: prefix + String(item.id) + earlySuffix,
                                              title: TodoTailContext.clean(item.title), subtitle: "",
                                              body: "还有 \(span(minutes))" + (item.dueHasTime ? "到期" : ""),
                                              category: earlyCategory, fireAt: early, pinned: item.dueHasTime))
                }
            }
            if fireAt > now {
                reminders.append(Reminder(identifier: prefix + String(item.id), title: TodoTailContext.clean(item.title), subtitle: "",
                                          body: TodoDue.describe(due, hasTime: item.dueHasTime, now: now, calendar: calendar) + "到期",
                                          category: item.dueHasTime ? timedCategory : allDayCategory,
                                          fireAt: fireAt, pinned: item.dueHasTime))
            }
            return reminders
        }
    }

    /// 90 → 「1 小时 30 分钟」
    static func span(_ minutes: Int) -> String {
        let parts = [(minutes / 1440, "天"), (minutes % 1440 / 60, "小时"), (minutes % 60, "分钟")]
        return parts.filter { $0.0 > 0 }.map { "\($0.0) \($0.1)" }.joined(separator: " ")
    }

    /// `todo-7`、`todo-7-early` → 7;不是待办的提醒 nil
    static func itemID(from identifier: String) -> Int? {
        guard identifier.hasPrefix(prefix) else { return nil }
        var number = identifier.dropFirst(prefix.count)
        if number.hasSuffix(earlySuffix) { number = number.dropLast(earlySuffix.count) }
        return Int(number)
    }
}

/// 到点提醒的协调(ADR-0054):开关与「只有日期的待办几点提醒」存在用户默认值里;账变了、设置变了就整批重排;
/// 通知上的按钮由它直接改账——那是用户亲手点的,不过主 Agent、不开一轮
@MainActor
final class TodoReminderCoordinator {
    nonisolated static let enabledKey = "vela.todoDueReminder"
    nonisolated static let allDayTimeKey = "vela.allDayReminderTime"
    nonisolated static let defaultAllDayTime = "09:00"
    /// 「只有日期的待办几点提醒」的选项:06:00 到 22:00,每半小时
    nonisolated static let allDayChoices: [String] = (12...44).compactMap { quarter in
        String(format: "%02d:%02d", quarter / 2, quarter % 2 == 0 ? 0 : 30)
    }

    /// 系统不给发通知时设置页上的一句话
    nonisolated static let deniedText = "系统没让 Vela 发通知。到「系统设置 › 通知」里打开 Vela 的通知,再回来开这个开关。"
    nonisolated static let notificationsSettingsURL = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension")!
    /// 账连着改几次只重排一次
    nonisolated static let debounce = Duration.milliseconds(300)
    /// 「推迟 1 小时」推迟多久
    nonisolated static let snoozeInterval: TimeInterval = 3600

    private let store: any TodoStoring
    private let center: any ReminderCenter
    private let defaults: UserDefaults
    private let now: @MainActor () -> Date
    private let calendar: Calendar
    private var debounced: Task<Void, Never>?

    init(store: any TodoStoring, center: any ReminderCenter, defaults: UserDefaults,
         now: @escaping @MainActor () -> Date = Date.init, calendar: Calendar = .autoupdatingCurrent) {
        self.store = store
        self.center = center
        self.defaults = defaults
        self.now = now
        self.calendar = calendar
    }

    var isEnabled: Bool { defaults.bool(forKey: Self.enabledKey) }

    /// 账写了一次盘(组装根接在写盘广播上,ADR-0056 起是 `addCommitObserver`):去抖之后重排。开关没开就什么都不做——
    /// 关的那一次已经把排着的撤光了
    func bookChanged() {
        guard isEnabled else { return }
        debounced?.cancel()
        debounced = Task { @MainActor in
            try? await Task.sleep(for: Self.debounce)
            guard !Task.isCancelled else { return }
            await self.reschedule()
        }
    }

    /// 等去抖的那一次做完(测试用)
    func settle() async {
        await debounced?.value
    }

    /// 按当前的账与设置整批重排。开关没开、或系统没给权限:把排着的全撤掉
    func reschedule() async {
        guard isEnabled else {
            await center.withdraw(prefix: TodoReminderPlanner.prefix)
            return
        }
        guard await center.authorization() == .authorized else {
            DebugLog.write("待办的到点提醒开着,但系统没让 Vela 发通知;排着的全撤了")
            await center.withdraw(prefix: TodoReminderPlanner.prefix)
            return
        }
        let reminders = TodoReminderPlanner.plan(store.read(), allDayTime: allDayTime, now: now(), calendar: calendar)
        do {
            try await center.replace(prefix: TodoReminderPlanner.prefix, with: reminders)
        } catch {
            DebugLog.write("待办的到点提醒没排进去:\(error)")
        }
    }

    /// 开关:开的时候先向系统要权限,系统不给就不开、返回 false
    @discardableResult
    func setEnabled(_ enabled: Bool) async -> Bool {
        if enabled, await center.requestAuthorization() != .authorized {
            defaults.set(false, forKey: Self.enabledKey)
            return false
        }
        defaults.set(enabled, forKey: Self.enabledKey)
        await reschedule()
        return true
    }

    /// 系统那边的通知还让不让发(开关开着时才看):让发 nil,不让是一句说明
    func authorizationProblem() async -> String? {
        guard isEnabled, await center.authorization() != .authorized else { return nil }
        return Self.deniedText
    }

    /// 人点了通知上的按钮
    func handle(action: String, reminderID: String) async {
        guard let id = TodoReminderPlanner.itemID(from: reminderID) else { return }
        let time = now()
        let calendar = calendar
        do {
            switch action {
            case TodoReminderPlanner.completeAction:
                _ = try store.modify { $0.complete(id, at: time, calendar: calendar) }
            case TodoReminderPlanner.snoozeAction:
                _ = try store.modify { book in
                    guard let index = book.items.firstIndex(where: { $0.id == id }), !book.items[index].isDone,
                          let due = book.items[index].due else { return }
                    // 重复的记住这一次原来的到期(连推两次也只记最早那个),下一次从它数
                    if book.items[index].repeats?.anchor == nil { book.items[index].repeats?.anchor = due }
                    // 已经过了的从现在推迟,没到的从到期推迟;只有日期的挪到(今天或到期那天,取晚的)第二天
                    book.items[index].due = book.items[index].dueHasTime
                        ? max(time, due).addingTimeInterval(Self.snoozeInterval)
                        : calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: max(time, due)))
                }
            default:
                return // 点通知本体(打开对话窗口)在委托那头做,与这里无关
            }
        } catch {
            DebugLog.write("通知上的按钮没改成待办 t\(id):\(error)")
            await center.post(Reminder(identifier: TodoReminderPlanner.prefix + "failed", title: "没改成",
                                       subtitle: "", body: "待办 t\(id) 没改成:\(error)", category: "", fireAt: nil))
        }
    }

    private var allDayTime: (hour: Int, minute: Int) {
        let written = defaults.string(forKey: Self.allDayTimeKey) ?? Self.defaultAllDayTime
        return ScheduleSpec.time(written) ?? (hour: 9, minute: 0)
    }
}
