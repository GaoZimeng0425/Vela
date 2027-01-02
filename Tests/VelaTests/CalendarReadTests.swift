import AgentCore
import Foundation
import Session
import Testing
import TestTempRoot
import TestWaits
@testable import Vela

/// 假的日历:记着日历表与日程,授权状态可拨;记下每次要的区间,不碰系统
final class FakeCalendarStore: CalendarStoring, @unchecked Sendable {
    private let lock = NSLock()
    private(set) var requested = 0
    var status: CalendarAuthorization
    var lists: [CalendarList]
    var items: [CalendarEvent]
    /// 每次要的区间与日历名单(先要的在前)
    private(set) var asked: [(from: Date, to: Date, ids: [String])] = []

    init(status: CalendarAuthorization = .authorized, lists: [CalendarList] = [], events: [CalendarEvent] = []) {
        self.status = status
        self.lists = lists
        items = events
    }

    func authorization() async -> CalendarAuthorization { status }

    func requestAuthorization() async -> CalendarAuthorization {
        lock.withLock { requested += 1 }
        return status
    }

    func calendars() async throws -> [CalendarList] {
        guard status == .authorized else { throw CalendarStoreProblem.denied }
        return lists
    }

    func events(from: Date, to: Date, calendarIDs: [String]) async throws -> [CalendarEvent] {
        lock.withLock { asked.append((from, to, calendarIDs)) }
        guard status == .authorized else { throw CalendarStoreProblem.denied }
        return items.filter { event in
            event.end > from && event.start < to && (calendarIDs.isEmpty || event.calendarID.map(calendarIDs.contains) == true)
        }
        .sorted { ($0.start, $0.id) < ($1.start, $1.id) }
    }

    func event(id: String) async throws -> CalendarEvent? {
        guard status == .authorized else { throw CalendarStoreProblem.denied }
        return lock.withLock { items.first { $0.id == id } }
    }

    func add(_ draft: EventDraft) async throws -> CalendarEvent {
        let event = CalendarEvent(id: "new-\(items.count + 1)", title: draft.title, start: draft.start, end: draft.end, allDay: draft.allDay,
                                  location: draft.location, notes: draft.notes, calendarID: draft.calendarID, calendarTitle: nil,
                                  recurring: false, hasAttendees: false, timeZone: draft.timeZone)
        lock.withLock { items.append(event) }
        return event
    }

    func update(id: String, to draft: EventDraft) async throws -> CalendarEvent {
        guard let index = items.firstIndex(where: { $0.id == id }) else { throw CalendarStoreProblem.notFound }
        let old = items[index]
        let event = CalendarEvent(id: old.id, title: draft.title, start: draft.start, end: draft.end, allDay: draft.allDay,
                                  location: draft.location, notes: draft.notes, calendarID: old.calendarID, calendarTitle: old.calendarTitle,
                                  recurring: old.recurring, hasAttendees: old.hasAttendees, timeZone: draft.timeZone ?? old.timeZone)
        lock.withLock { items[index] = event }
        return event
    }

    func cancel(id: String) async throws {
        guard items.contains(where: { $0.id == id }) else { throw CalendarStoreProblem.notFound }
        lock.withLock { items.removeAll { $0.id == id } }
    }
}

/// 能拨的「现在」
@MainActor
final class BriefClock {
    var now: Date

    init(_ now: Date) { self.now = now }
}

/// 数晨报进到「取日程」几遍
@MainActor
final class BriefProbe {
    var entered = 0
}

/// 日程这一批(ADR-0055):到期说法新添的几种、找空档、两个只读工具、晨报、设置页的数据
@MainActor
@Suite("CalendarRead", .timeLimit(.minutes(5)))
struct CalendarReadTests {
    /// 固定时区的日历;「现在」默认 2027-01-05(周二)07:00,所有日期都从它推,不碰真实时钟。
    /// 都不挂在主线程上:传给工具与存储的闭包是 `@Sendable` 的,里面也要调它们
    private nonisolated var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return calendar
    }

    private nonisolated func day(_ offset: Int, _ hour: Int = 0, _ minute: Int = 0) -> Date {
        let base = calendar.date(from: DateComponents(year: 2027, month: 1, day: 5, hour: hour, minute: minute))!
        return calendar.date(byAdding: .day, value: offset, to: base)!
    }

    /// 不在 2027-01-05 前后的日子
    private nonisolated func date(_ year: Int, _ month: Int, _ day: Int) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day))!
    }

    private nonisolated var now: Date { day(0, 7) }
    private nonisolated var today: Date { day(0) }

    private nonisolated func event(_ id: String, _ title: String, _ start: Date, _ end: Date, allDay: Bool = false,
                                   location: String? = nil, calendarID: String = "work") -> CalendarEvent {
        CalendarEvent(id: id, title: title, start: start, end: end, allDay: allDay, location: location, notes: nil,
                      calendarID: calendarID, calendarTitle: calendarID, recurring: false, hasAttendees: false)
    }

    private nonisolated func todo(_ id: Int, _ title: String, due: Date?, done: Date? = nil) -> TodoItem {
        TodoItem(id: id, title: title, note: nil, priority: nil, due: due, dueHasTime: false, createdAt: day(0), completedAt: done, doToday: false)
    }

    /// 只属于这一次测试的用户默认值
    private func scratchDefaults() -> (defaults: UserDefaults, name: String) {
        let name = TestTempRoot.suiteName("calendarRead")
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return (defaults, name)
    }

    private func tools(_ store: FakeCalendarStore, gate: CalendarGate = CalendarGate()) -> CalendarTools {
        CalendarTools(store: store, gate: gate, now: { self.now }, calendar: calendar)
    }

    private func enabledGate(ids: [String] = []) -> CalendarGate {
        let gate = CalendarGate()
        gate.set(CalendarGateState(enabled: true, calendarIDs: ids))
        return gate
    }

    /// 调一次工具,回结果写的那一行;失败的加上「失败:」,好一眼分清
    private func run(_ tools: CalendarTools, _ name: String, _ args: [String: String] = [:]) async -> String {
        let result = (try? await tools.execute(ToolCall(id: "c", name: name, args: args))) ?? .failure("抛错了")
        return result.ok ? result.detail : "失败:\(result.detail)"
    }

    // MARK: - 到期说法新添的几种

    @Test("「20分钟后」是从现在起算的一段,带时刻;0、超过一天、带符号的不认")
    func minutesFromNow() {
        #expect(TodoDue.parse("20分钟后", now: now, calendar: calendar) == TodoDue.Parsed(date: day(0, 7, 20), hasTime: true))
        #expect(TodoDue.parse("20 分钟后", now: now, calendar: calendar) == TodoDue.Parsed(date: day(0, 7, 20), hasTime: true))
        #expect(TodoDue.parse("0分钟后", now: now, calendar: calendar) == nil)
        #expect(TodoDue.parse("1441分钟后", now: now, calendar: calendar) == nil)
        #expect(TodoDue.parse("-5分钟后", now: now, calendar: calendar) == nil)
    }

    @Test("「大后天」;「1月10日」是今年这一天,过了就明年,没有这一天不认")
    func monthDay() {
        #expect(TodoDue.parse("大后天", now: now, calendar: calendar) == TodoDue.Parsed(date: day(3), hasTime: false))
        #expect(TodoDue.parse("1月10日", now: now, calendar: calendar) == TodoDue.Parsed(date: day(5), hasTime: false))
        #expect(TodoDue.parse("1月10日 14:00", now: now, calendar: calendar) == TodoDue.Parsed(date: day(5, 14), hasTime: true))
        #expect(TodoDue.parse("1月5日", now: now, calendar: calendar) == TodoDue.Parsed(date: today, hasTime: false))
        #expect(TodoDue.parse("12月5号", now: now, calendar: calendar) == TodoDue.Parsed(date: date(2027, 12, 5), hasTime: false)) // 今年还没到:今年
        #expect(TodoDue.parse("1月2日", now: now, calendar: calendar) == TodoDue.Parsed(date: date(2028, 1, 2), hasTime: false)) // 今年过了:明年
        #expect(TodoDue.parse("2月30日", now: now, calendar: calendar) == nil) // 不让系统顺到 3 月 2 日
        #expect(TodoDue.parse("13月1日", now: now, calendar: calendar) == nil)
        #expect(TodoDue.parse("1月", now: now, calendar: calendar) == nil)
    }

    // MARK: - 找空档

    @Test("窗口里没被有时刻的日程占住的时间;全天的不算占,叠在一起的合并,每段要够长")
    func freeSlots() {
        let window = day(0, 9)...day(0, 18)
        let busy = [event("a", "a", day(0, 10), day(0, 11)), event("b", "b", day(0, 10, 30), day(0, 12)),
                    event("all", "all", today, day(1), allDay: true), event("early", "early", day(0, 8), day(0, 9, 15))]
        #expect(FreeSlots.compute(window: window, busy: busy, atLeast: 1800)
            == [FreeSlot(start: day(0, 9, 15), end: day(0, 10)), FreeSlot(start: day(0, 12), end: day(0, 18))])
        #expect(FreeSlots.compute(window: window, busy: busy, atLeast: 4 * 3600) == [FreeSlot(start: day(0, 12), end: day(0, 18))])
        #expect(FreeSlots.compute(window: window, busy: [], atLeast: 1800) == [FreeSlot(start: day(0, 9), end: day(0, 18))])
    }

    // MARK: - 工具

    @Test("开关没开:目录里没有日程工具,调了也只回一句话")
    func toolsDisabled() async {
        let store = FakeCalendarStore(events: [event("e1", "站会", day(0, 9, 30), day(0, 10))])
        let tools = tools(store)
        #expect(tools.specs.isEmpty)
        let line = await run(tools, MainAgentToolName.calendarEvents)
        #expect(line.contains("没开"))
        #expect(store.asked.isEmpty)
    }

    @Test("看日程:按说法定区间,只读勾选的日历,一行一条带编号;空的说没有")
    func listEvents() async {
        let store = FakeCalendarStore(events: [
            event("e1", "站会", day(0, 9, 30), day(0, 10), location: "会议室 A"),
            event("e2", "放假", today, day(1), allDay: true),
            event("secret", "私人", day(0, 15), day(0, 16), calendarID: "home"),
        ])
        let tools = tools(store, gate: enabledGate(ids: ["work"]))
        #expect(tools.specs.map(\.name) == [MainAgentToolName.calendarEvents, MainAgentToolName.calendarFree])

        let twoDays = await run(tools, MainAgentToolName.calendarEvents, ["from": "今天", "days": "2"])
        #expect(twoDays == "日程 2 条:\n01-05 全天 放假·work id:e2\n01-05 09:30–10:00 站会(会议室 A)·work id:e1")
        #expect(store.asked.last?.from == today)
        #expect(store.asked.last?.to == day(2))
        #expect(store.asked.last?.ids == ["work"])

        let empty = await run(tools, MainAgentToolName.calendarEvents, ["from": "明天"])
        #expect(empty == "明天没有日程。")
        let badDays = await run(tools, MainAgentToolName.calendarEvents, ["days": "0"])
        #expect(badDays.hasPrefix("失败:days"))
        let badDay = await run(tools, MainAgentToolName.calendarEvents, ["from": "下辈子"])
        #expect(badDay.hasPrefix("失败:日期"))

        // 超过 200 条只列前 200 条,末尾说还有几条
        let crowd = (1...201).map { event("m\($0)", "会\($0)", day(0, 8), day(0, 9)) }
        let many = await run(self.tools(FakeCalendarStore(events: crowd), gate: enabledGate()), MainAgentToolName.calendarEvents)
        #expect(many.hasPrefix("日程 201 条:\n") && many.hasSuffix("\n…还有 1 条没列出(缩小 days)"))
        #expect(many.components(separatedBy: "\n").count == 202)
    }

    @Test("系统不给读:工具把原因说清楚")
    func listDenied() async {
        let line = await run(tools(FakeCalendarStore(status: .denied), gate: enabledGate()), MainAgentToolName.calendarEvents)
        #expect(line == "失败:系统没让 Vela 读日历")
    }

    @Test("找空档:默认 09:00 到 18:00、至少 30 分钟;全天的不算占时间;没有就说没有")
    func freeTool() async {
        let store = FakeCalendarStore(events: [
            event("a", "a", day(0, 10), day(0, 11)), event("b", "b", day(0, 13), day(0, 14)),
            event("all", "all", today, day(1), allDay: true),
        ])
        let tools = tools(store, gate: enabledGate())
        let half = await run(tools, MainAgentToolName.calendarFree)
        #expect(half == "至少 30 分钟的空档 3 段:\n09:00–10:00\n11:00–13:00\n14:00–18:00")
        let long = await run(tools, MainAgentToolName.calendarFree, ["minutes": "150"])
        #expect(long == "至少 150 分钟的空档 1 段:\n14:00–18:00") // 11:00–13:00 只有 120 分钟,不够
        // 把窗口缩到 10:00 到 17:00(420 分钟),要 480 分钟的就没有
        let none = await run(tools, MainAgentToolName.calendarFree, ["day": "明天", "minutes": "480", "earliest": "10:00", "latest": "17:00"])
        #expect(none == "明天10:00到17:00没有至少 480 分钟的空档。")
        let tooLong = await run(tools, MainAgentToolName.calendarFree, ["minutes": "481"])
        #expect(tooLong.hasPrefix("失败:minutes"))
        let badClock = await run(tools, MainAgentToolName.calendarFree, ["earliest": "9点"])
        #expect(badClock.hasPrefix("失败:earliest"))
    }

    // MARK: - 晨报写什么

    @Test("晨报:全天的在前,再到期的待办(过期的在前);两样都没有就不发;别的日子的不算")
    func briefCompose() {
        #expect(MorningBrief.compose(events: [], todos: [], now: now, calendar: calendar) == nil)

        let events = [event("e1", "站会", day(0, 9, 30), day(0, 10), location: "会议室 A"),
                      event("e2", "元旦", today, day(1), allDay: true),
                      event("late", "明天的", day(1, 9), day(1, 10)), event("old", "昨天的", day(-1, 9), today)]
        let todos = [todo(1, "交报告", due: day(-2)), todo(2, "买牛奶", due: today), todo(3, "做完了的", due: today, done: now),
                     todo(4, "下个月的", due: day(40))]
        #expect(MorningBrief.compose(events: events, todos: todos, now: now, calendar: calendar)
            == Reminder(identifier: "brief-2027-01-05", title: "今天的安排", subtitle: "2 件日程 · 2 件待办到期",
                        body: "全天 元旦\n09:30 站会 会议室 A\n待办 交报告(已过期)\n待办 买牛奶", category: "", fireAt: nil))
    }

    @Test("晨报各最多列几条,多出来的数一行")
    func briefLimits() {
        let events = (1...6).map { event("e\($0)", "会\($0)", day(0, 8 + $0), day(0, 8 + $0, 30)) }
        let todos = (1...5).map { todo($0, "事\($0)", due: today) }
        let brief = MorningBrief.compose(events: events, todos: todos, now: now, calendar: calendar)
        #expect(brief?.body == "09:00 会1\n10:00 会2\n11:00 会3\n12:00 会4\n…还有 2 件日程\n待办 事1\n待办 事2\n待办 事3\n…还有 2 件待办到期")
        #expect(brief?.subtitle == "6 件日程 · 5 件待办到期")
    }

    // MARK: - 晨报什么时候发

    @Test("晨报:没到点只拨闹钟;到点发一次;晚了 5 小时补发,晚了 7 小时不补;一天只发一次")
    func briefSchedule() async throws {
        let scratch = scratchDefaults()
        defer { scratch.defaults.removePersistentDomain(forName: scratch.name) }
        let clock = BriefClock(day(0, 7))
        let todos = InMemoryTodoStore()
        _ = try todos.modify { $0.items.append(todo(1, "交报告", due: today)) }
        let center = FakeReminderCenter()
        let timer = ManualTimer()
        let brief = MorningBrief(events: { _, _ in [] }, todos: todos, center: center, defaults: scratch.defaults, timer: timer,
                                 now: { clock.now }, calendar: calendar, isEnabled: { true }, time: { (hour: 8, minute: 0) }, observeWake: false)

        await brief.refresh()
        #expect(center.posted.isEmpty)
        #expect(timer.armedAt == day(0, 8))

        clock.now = day(0, 8)
        timer.ring()
        // 到点那一遍做完的标志是闹钟拨到了明天(发完才拨)。发通知那一步会让出主线程,只看「发了几条」会早一步
        let settled = await TestWaits.untilOnMain { timer.armedAt == day(1, 8) }
        #expect(settled)
        #expect(center.posted.count == 1)
        #expect(center.posted.first?.identifier == "brief-2027-01-05")

        // 同一天再怎么重看(醒来、改设置)都不再发
        await brief.refresh()
        #expect(center.posted.count == 1)

        // 第二天 Mac 睡到下午一点:晚 5 小时,补发
        clock.now = day(1, 13)
        await brief.refresh()
        #expect(center.posted.map(\.identifier) == ["brief-2027-01-05", "brief-2027-01-06"])
        #expect(timer.armedAt == day(2, 8))

        // 第三天睡到下午三点:晚 7 小时,不补,只拨明天的
        clock.now = day(2, 15)
        await brief.refresh()
        #expect(center.posted.count == 2)
        #expect(timer.armedAt == day(3, 8))
    }

    @Test("晨报:到点那一遍还在等日程,另一遍重看(醒来、改设置)进来,今天仍只发一遍")
    func briefOnceWhenOverlapping() async throws {
        let scratch = scratchDefaults()
        defer { scratch.defaults.removePersistentDomain(forName: scratch.name) }
        let latch = Latch()
        defer { latch.open() } // 哪一步红了也放行,别挂着
        let probe = BriefProbe()
        let clock = BriefClock(day(0, 7))
        let todos = InMemoryTodoStore()
        _ = try todos.modify { $0.items.append(todo(1, "交报告", due: today)) } // 有内容才发得出来
        let center = FakeReminderCenter()
        let timer = ManualTimer()
        let brief = MorningBrief(events: { _, _ in
            probe.entered += 1
            await latch.wait() // 取日程这一步卡着,直到测试放行
            return []
        }, todos: todos, center: center, defaults: scratch.defaults, timer: timer, now: { clock.now }, calendar: calendar,
        isEnabled: { true }, time: { (hour: 8, minute: 0) }, observeWake: false)
        await brief.refresh()
        clock.now = day(0, 8)
        timer.ring()
        let waiting = await TestWaits.untilOnMain { probe.entered == 1 } // 到点那一遍已经进到「取日程」
        #expect(waiting)

        await brief.refresh() // 这会儿另一遍进来:不该再进「取日程」,更不该发
        #expect(probe.entered == 1)
        #expect(center.posted.isEmpty)

        latch.open()
        let sent = await TestWaits.untilOnMain { center.posted.count == 1 }
        #expect(sent)
        #expect(probe.entered == 1)
        #expect(timer.armedAt == day(1, 8))
    }

    @Test("晨报的开关关着:不拨闹钟")
    func briefDisabled() async {
        let scratch = scratchDefaults()
        defer { scratch.defaults.removePersistentDomain(forName: scratch.name) }
        let timer = ManualTimer()
        let brief = MorningBrief(events: { _, _ in [] }, todos: InMemoryTodoStore(), center: FakeReminderCenter(), defaults: scratch.defaults,
                                 timer: timer, now: { self.now }, calendar: calendar, isEnabled: { false }, time: { (hour: 8, minute: 0) },
                                 observeWake: false)
        await brief.refresh()
        #expect(timer.armedAt == nil)
    }

    // MARK: - 设置

    @Test("读日历的开关:系统不给就开不成并说明;给了才列日历、工具那头才打开;关上就关上")
    func readingToggle() async {
        let scratch = scratchDefaults()
        defer { scratch.defaults.removePersistentDomain(forName: scratch.name) }
        let store = FakeCalendarStore(status: .notDetermined, lists: [CalendarList(id: "a", title: "工作", writable: true)])
        var changes = 0
        let model = CalendarSettingsModel(store: store, notifications: FakeReminderCenter(), defaults: scratch.defaults)
        model.onChange = { changes += 1 }
        #expect(model.canRead == false)
        #expect(model.gate.state.enabled == false)

        store.status = .denied
        let denied = await model.setReading(true)
        #expect(denied == false)
        #expect(model.reading == false)
        #expect(model.problem == CalendarSettingsModel.deniedText)
        #expect(store.requested == 1)

        store.status = .authorized
        let opened = await model.setReading(true)
        #expect(opened)
        #expect(model.canRead)
        #expect(model.calendars.map(\.id) == ["a"])
        #expect(model.problem == nil)
        #expect(model.gate.state.enabled == true)
        #expect(store.requested == 2) // 两次「开」各要过一次权限

        let closed = await model.setReading(false)
        #expect(closed)
        #expect(model.gate.state.enabled == false)
        #expect(store.requested == 2) // 关的时候不再要权限
        #expect(changes == 3)
    }

    @Test("勾日历:没存名单就是全勾;取消勾一个要把其余的记下来;最后一个不让取消;又全勾上就不存名单")
    func selectCalendars() async {
        let scratch = scratchDefaults()
        defer { scratch.defaults.removePersistentDomain(forName: scratch.name) }
        let store = FakeCalendarStore(lists: ["a", "b", "c"].map { CalendarList(id: $0, title: $0, writable: true) })
        scratch.defaults.set(true, forKey: CalendarSettingsModel.readingKey)
        let model = CalendarSettingsModel(store: store, notifications: FakeReminderCenter(), defaults: scratch.defaults)
        await model.restore()
        #expect([model.isSelected("a"), model.isSelected("b"), model.isSelected("c")] == [true, true, true])

        model.select("b", false)
        #expect(model.selectedCalendarIDs == ["a", "c"])
        #expect(model.isSelected("b") == false)
        #expect(model.gate.state.calendarIDs == ["a", "c"])

        model.select("a", false)
        #expect(model.selectedCalendarIDs == ["c"])
        model.select("c", false)
        #expect(model.selectedCalendarIDs == ["c"]) // 最后一个留着

        model.select("b", true)
        #expect(model.selectedCalendarIDs == ["c", "b"]) // a 还没勾回来:还记着名单
        model.select("a", true)
        #expect(model.selectedCalendarIDs.isEmpty) // 又全勾上了:不存名单
        #expect(model.isSelected("a"))
    }

    @Test("晨报的开关:系统不给发通知就开不成")
    func briefToggle() async {
        let scratch = scratchDefaults()
        defer { scratch.defaults.removePersistentDomain(forName: scratch.name) }
        let center = FakeReminderCenter()
        center.status = .denied
        let model = CalendarSettingsModel(store: FakeCalendarStore(), notifications: center, defaults: scratch.defaults)
        let refused = await model.setBriefEnabled(true)
        #expect(refused == false)
        #expect(model.briefEnabled == false)
        center.status = .authorized
        let opened = await model.setBriefEnabled(true)
        #expect(opened)
        #expect(scratch.defaults.bool(forKey: CalendarSettingsModel.briefEnabledKey))
        #expect(model.briefTimeParts.hour == 8) // 没设过:默认 08:00
    }
}
