import EventKit
import Foundation

/// 系统「日历」里的一个日历表(ADR-0055)
struct CalendarList: Equatable, Identifiable, Sendable {
    let id: String
    let title: String
    /// 能不能往里写(订阅来的、节假日那些是只读的)
    let writable: Bool
}

/// 一条日程:有起止时刻、到时候人要在场的事
struct CalendarEvent: Equatable, Identifiable, Sendable {
    let id: String
    let title: String
    let start: Date
    let end: Date
    let allDay: Bool
    let location: String?
    let notes: String?
    let calendarID: String?
    let calendarTitle: String?
    /// 按重复规则生成的一串里的一条
    let recurring: Bool
    /// 有参会人:改、取消会给别人发邀请或取消信
    let hasAttendees: Bool
}

/// 要建一条、或把一条改成什么样
struct EventDraft: Equatable, Sendable {
    var title: String
    var start: Date
    var end: Date
    var allDay: Bool = false
    var location: String?
    var notes: String?
    /// 放进哪个日历;nil 是系统默认的那个
    var calendarID: String?
}

/// 系统让不让 Vela 读日历。「家长控制」「只许写」这些读不到的都算没给(`denied`)
enum CalendarAuthorization: Equatable, Sendable {
    case notDetermined
    case denied
    case authorized
}

/// 日历这头出的事,一句话说给人听
enum CalendarStoreProblem: Error, Equatable {
    case denied
    /// 那个日历只读
    case readOnly
    /// 没有这条日程(删了,或不在这几个日历里)
    case notFound
    /// 重复的日程第一版不改、不取消
    case recurring
    /// 有参会人:改、取消会给别人发信
    case hasAttendees
    /// 结束不晚于开始
    case badRange
    /// 缺了必填的参数
    case missing(String)
    /// 时刻的说法认不出
    case unknownTime(String)
    /// 第一版不建、不改跨天的
    case crossDay
    /// 改的时候一个字段都没给
    case nothingToChange

    var text: String {
        switch self {
        case .denied: "系统没让 Vela 读日历"
        case .readOnly: "那个日历是只读的"
        case .notFound: "没有这条日程"
        case .recurring: "这是一串重复的日程,现在只支持不重复的;要改请在日历应用里改"
        case .hasAttendees: "这条日程有参会人,改了或取消会给别人发信;请在日历应用里自己改"
        case .badRange: "结束要比开始晚"
        case .missing(let key): "缺 \(key)"
        case .unknownTime(let written):
            "时刻「\(written)」认不出:可以说今天、明天、明天 14:00、周X(如「周四」)、下周X、N 天后、N 分钟后、1月10日,或 2027-01-05 09:00"
        case .crossDay: "日程不能跨天:请拆成几条,或在日历应用里建"
        case .nothingToChange: "没有要改的:给 title、start、end、location、notes 里要改的那些"
        }
    }
}

/// 系统「日历」的读写口(ADR-0055)。测试换成假的
protocol CalendarStoring: Sendable {
    func authorization() async -> CalendarAuthorization
    /// 向系统要读日历的权限(系统只问一次),返回要完之后的状态
    func requestAuthorization() async -> CalendarAuthorization
    func calendars() async throws -> [CalendarList]
    /// `from` 到 `to` 之间的日程,按开始时刻排;`calendarIDs` 空的是全部
    func events(from: Date, to: Date, calendarIDs: [String]) async throws -> [CalendarEvent]
    /// 按编号取一条(改、取消之前看一眼);没有 nil
    func event(id: String) async throws -> CalendarEvent?
    func add(_ draft: EventDraft) async throws -> CalendarEvent
    func update(id: String, to draft: EventDraft) async throws -> CalendarEvent
    func cancel(id: String) async throws
}

/// `EventKit` 的实现:系统「日历」应用里的数据。事件库不是线程安全的,所有调用都排在同一条串行队列上
final class EventKitCalendarStore: CalendarStoring, @unchecked Sendable {
    private let queue = DispatchQueue(label: "vela.calendar.store", qos: .userInitiated)
    private var held: EKEventStore?

    /// 事件库:第一次用时建,之后一直用同一个(建一次很贵)。只在 `queue` 上调
    private var store: EKEventStore {
        if let held { return held }
        let created = EKEventStore()
        held = created
        return created
    }

    func authorization() async -> CalendarAuthorization {
        Self.reading(EKEventStore.authorizationStatus(for: .event))
    }

    func requestAuthorization() async -> CalendarAuthorization {
        let granted: Bool = await withCheckedContinuation { continuation in
            queue.async { [self] in
                store.requestFullAccessToEvents { granted, _ in continuation.resume(returning: granted) }
            }
        }
        if granted { return .authorized }
        return await authorization()
    }

    /// 系统的状态翻成「让不让读」:macOS 14 起「只许写」单列一种,读不到的一律算没给
    private static func reading(_ status: EKAuthorizationStatus) -> CalendarAuthorization {
        switch status {
        case .notDetermined: return .notDetermined
        case .fullAccess: return .authorized
        case .writeOnly, .denied, .restricted: return .denied
        @unknown default: return .denied
        }
    }

    func calendars() async throws -> [CalendarList] {
        try await run { store in
            try Self.checkAuthorized()
            return store.calendars(for: .event).map {
                CalendarList(id: $0.calendarIdentifier, title: $0.title, writable: $0.allowsContentModifications)
            }
        }
    }

    func events(from: Date, to: Date, calendarIDs: [String]) async throws -> [CalendarEvent] {
        try await run { store in
            try Self.checkAuthorized()
            let lists = store.calendars(for: .event)
            let scope = calendarIDs.isEmpty ? lists : lists.filter { calendarIDs.contains($0.calendarIdentifier) }
            return store.events(matching: store.predicateForEvents(withStart: from, end: to, calendars: scope))
                .map(Self.view)
                .sorted { ($0.start, $0.id) < ($1.start, $1.id) }
        }
    }

    func event(id: String) async throws -> CalendarEvent? {
        try await run { store in
            try Self.checkAuthorized()
            return store.event(withIdentifier: id).map(Self.view)
        }
    }

    /// 建的日程不带参会人(`EKEvent(eventStore:)` 新建的本来就没有)
    func add(_ draft: EventDraft) async throws -> CalendarEvent {
        try await run { store in
            try Self.checkAuthorized()
            let event = EKEvent(eventStore: store)
            Self.apply(draft, to: event)
            guard let target = Self.target(draft.calendarID, in: store), target.allowsContentModifications else {
                throw CalendarStoreProblem.readOnly
            }
            event.calendar = target
            try store.save(event, span: .thisEvent, commit: true)
            return Self.view(event)
        }
    }

    func update(id: String, to draft: EventDraft) async throws -> CalendarEvent {
        try await run { store in
            try Self.checkAuthorized()
            guard let event = store.event(withIdentifier: id) else { throw CalendarStoreProblem.notFound }
            try Self.checkEditable(event)
            Self.apply(draft, to: event)
            try store.save(event, span: .thisEvent, commit: true)
            return Self.view(event)
        }
    }

    func cancel(id: String) async throws {
        try await run { store in
            try Self.checkAuthorized()
            guard let event = store.event(withIdentifier: id) else { throw CalendarStoreProblem.notFound }
            try Self.checkEditable(event)
            try store.remove(event, span: .thisEvent, commit: true)
        }
    }

    // MARK: - 队列上的几步

    /// 排到队列上做一件事
    private func run<T: Sendable>(_ body: @escaping @Sendable (EKEventStore) throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                continuation.resume(with: Result { try body(store) })
            }
        }
    }

    private static func checkAuthorized() throws {
        guard reading(EKEventStore.authorizationStatus(for: .event)) == .authorized else { throw CalendarStoreProblem.denied }
    }

    /// 改、取消之前:重复的一串与有参会人的不碰(前者只动这一次要另走一套,后者会给别人发信)
    private static func checkEditable(_ event: EKEvent) throws {
        if event.hasRecurrenceRules { throw CalendarStoreProblem.recurring }
        if !(event.attendees ?? []).isEmpty { throw CalendarStoreProblem.hasAttendees }
    }

    private static func target(_ id: String?, in store: EKEventStore) -> EKCalendar? {
        let lists = store.calendars(for: .event)
        if let id { return lists.first { $0.calendarIdentifier == id } }
        return store.defaultCalendarForNewEvents ?? lists.first { $0.allowsContentModifications }
    }

    private static func apply(_ draft: EventDraft, to event: EKEvent) {
        event.title = draft.title
        event.startDate = draft.start
        event.endDate = draft.end
        event.isAllDay = draft.allDay
        event.location = draft.location
        event.notes = draft.notes
    }

    private static func view(_ event: EKEvent) -> CalendarEvent {
        CalendarEvent(id: event.eventIdentifier, title: event.title ?? "", start: event.startDate, end: event.endDate,
                      allDay: event.isAllDay, location: event.location, notes: event.notes,
                      calendarID: event.calendar?.calendarIdentifier, calendarTitle: event.calendar?.title,
                      recurring: event.hasRecurrenceRules, hasAttendees: !(event.attendees ?? []).isEmpty)
    }
}
