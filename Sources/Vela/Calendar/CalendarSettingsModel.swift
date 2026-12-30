import Combine
import Foundation

/// 日程工具与晨报每一轮要读的「开没开、读哪几个」:放在一把锁后面,哪条线程都能同步读(工具目录是同步取的)
final class CalendarGate: @unchecked Sendable {
    private let lock = NSLock()
    private var current = CalendarGateState()

    var state: CalendarGateState {
        lock.withLock { current }
    }

    func set(_ state: CalendarGateState) {
        lock.withLock { current = state }
    }
}

struct CalendarGateState: Equatable, Sendable {
    var enabled = false
    /// 读哪几个日历;空的是全部
    var calendarIDs: [String] = []
    /// 新建的日程放进哪个日历;nil 是系统默认的那个
    var newEventCalendarID: String?
}

/// 「日程」页的数据(ADR-0055):读不读系统日历、读哪几个、新建的放进哪个、晨报开不开与几点。页面只读它,开关只经这里;
/// 主 Agent 的日程工具与晨报经 `gate` 取「开没开、读哪几个、新建的放进哪个」
@MainActor
final class CalendarSettingsModel: ObservableObject {
    static let readingKey = "vela.calendar.reading"
    static let calendarIDsKey = "vela.calendar.ids"
    static let newEventCalendarKey = "vela.calendar.newEventID"
    static let briefEnabledKey = "vela.brief.enabled"
    static let briefTimeKey = "vela.brief.time"
    static let defaultBriefTime = "08:00"
    /// 「晨报几点」的选项:06:00 到 11:00,每半小时
    static let briefTimeChoices: [String] = (12...22).compactMap { String(format: "%02d:%02d", $0 / 2, $0 % 2 == 0 ? 0 : 30) }
    static let deniedText = "系统没让 Vela 读日历。到「系统设置 › 隐私与安全性 › 日历」里打开 Vela,再回来开这个开关。"
    static let privacyURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_CalendarServices")!

    @Published private(set) var reading: Bool
    @Published private(set) var authorization: CalendarAuthorization = .notDetermined
    @Published private(set) var calendars: [CalendarList] = []
    @Published private(set) var problem: String?
    @Published private(set) var briefEnabled: Bool
    /// 晨报几点(HH:mm);改了就存下、叫一声 `onChange`
    @Published var briefTime: String {
        didSet {
            guard briefTime != oldValue else { return }
            defaults.set(briefTime, forKey: Self.briefTimeKey)
            onChange?()
        }
    }

    /// 新建的日程放进哪个日历(用户选的);改了就存下、同步给工具
    @Published var newEventCalendarID: String? {
        didSet {
            guard newEventCalendarID != oldValue else { return }
            defaults.set(newEventCalendarID, forKey: Self.newEventCalendarKey)
            sync()
        }
    }

    /// 工具与晨报每一轮读的那一份;这里每改一次就同步过去
    let gate = CalendarGate()
    private let store: any CalendarStoring
    private let notifications: any ReminderCenter
    private let defaults: UserDefaults
    /// 开关、勾选、晨报的时刻变了:晨报靠它重看
    var onChange: (@MainActor () -> Void)?

    init(store: any CalendarStoring, notifications: any ReminderCenter, defaults: UserDefaults = .standard) {
        self.store = store
        self.notifications = notifications
        self.defaults = defaults
        reading = defaults.bool(forKey: Self.readingKey)
        briefEnabled = defaults.bool(forKey: Self.briefEnabledKey)
        briefTime = defaults.string(forKey: Self.briefTimeKey) ?? Self.defaultBriefTime
        newEventCalendarID = defaults.string(forKey: Self.newEventCalendarKey)
        gate.set(CalendarGateState(enabled: false, calendarIDs: selectedCalendarIDs))
    }

    /// 现在能不能读:开关开着、系统给了权限
    var canRead: Bool { reading && authorization == .authorized }

    /// 读哪几个日历;空的是全部
    var selectedCalendarIDs: [String] { defaults.stringArray(forKey: Self.calendarIDsKey) ?? [] }

    /// 新建的日程能放进哪些日历:勾选了的、可写的(订阅来的、节假日那些写不进去)
    var writableCalendars: [CalendarList] { calendars.filter { isSelected($0.id) && $0.writable } }

    /// 新建的日程实际放进哪个:用户选的那个现在不让写了(后来取消勾了、日历没了)就是 nil,系统默认的
    var newEventTarget: String? {
        guard let id = newEventCalendarID, writableCalendars.contains(where: { $0.id == id }) else { return nil }
        return id
    }

    /// 没存名单就是全勾着(以后新加的日历自动算进来)
    func isSelected(_ id: String) -> Bool {
        let selected = selectedCalendarIDs
        return selected.isEmpty || selected.contains(id)
    }

    /// 勾或取消勾一个日历。最后一个不让取消——「一个都没有」与「全部」在存法上分不开
    func select(_ id: String, _ on: Bool) {
        var selected = calendars.filter { isSelected($0.id) }.map(\.id)
        if on {
            guard !selected.contains(id) else { return }
            selected.append(id)
        } else {
            guard selected.count > 1 else { return }
            selected.removeAll { $0 == id }
        }
        let every = Set(calendars.map(\.id))
        defaults.set(selected.isEmpty || Set(selected) == every ? nil : selected, forKey: Self.calendarIDsKey)
        sync()
    }

    /// 启动时(上次开着):再看一眼权限与日历表
    func restore() async {
        guard reading else { return }
        authorization = await store.authorization()
        guard authorization == .authorized else {
            problem = Self.deniedText
            sync()
            return
        }
        await loadCalendars()
        sync()
    }

    /// 开关:开的时候先向系统要权限,系统不给就不开
    @discardableResult
    func setReading(_ wanted: Bool) async -> Bool {
        if wanted {
            authorization = await store.requestAuthorization()
            guard authorization == .authorized else {
                reading = false
                defaults.set(false, forKey: Self.readingKey)
                problem = Self.deniedText
                sync()
                return false
            }
        }
        reading = wanted
        defaults.set(wanted, forKey: Self.readingKey)
        problem = nil
        if wanted { await loadCalendars() }
        sync()
        return true
    }

    /// 晨报的开关:开的时候先要发通知的权限,系统不给就不开
    @discardableResult
    func setBriefEnabled(_ wanted: Bool) async -> Bool {
        if wanted, await notifications.requestAuthorization() != .authorized { return false }
        briefEnabled = wanted
        defaults.set(wanted, forKey: Self.briefEnabledKey)
        onChange?()
        return true
    }

    /// 晨报几点的时与分
    var briefTimeParts: (hour: Int, minute: Int) { ScheduleSpec.time(briefTime) ?? (hour: 8, minute: 0) }

    private func loadCalendars() async {
        do {
            calendars = try await store.calendars().sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        } catch {
            calendars = []
            problem = CalendarStoreProblem.denied.text + ";到「系统设置 › 隐私与安全性 › 日历」里看"
        }
    }

    /// 把「开没开、读哪几个、新建的放进哪个」同步给工具与晨报,再叫一声
    private func sync() {
        gate.set(CalendarGateState(enabled: canRead, calendarIDs: selectedCalendarIDs, newEventCalendarID: newEventTarget))
        onChange?()
    }
}
