import AgentCore
import Foundation
import Session
import Testing
import TestTempRoot
@testable import Vela

/// 这一轮用户说的话(可拨)
@MainActor
final class CalendarPerson {
    var lines: [TurnUserInput] = []
}

/// 日程第三批(ADR-0055 第 9–11 条):建、改、取消三个工具——时刻换算、只认用户亲口说的话、有参会人的与重复的不碰、放进哪个日历。
/// 固定时区;「现在」2027-01-05(周二)07:00。假日历与闹钟的替身与 `CalendarReadTests` 共用
@MainActor
@Suite("CalendarWrite", .timeLimit(.minutes(5)))
struct CalendarWriteTests {
    private nonisolated var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return calendar
    }

    private nonisolated func day(_ offset: Int, _ hour: Int = 0, _ minute: Int = 0) -> Date {
        let base = calendar.date(from: DateComponents(year: 2027, month: 1, day: 5, hour: hour, minute: minute))!
        return calendar.date(byAdding: .day, value: offset, to: base)!
    }

    private nonisolated var now: Date { day(0, 7) }

    private nonisolated func event(_ id: String, _ title: String, _ start: Date, _ end: Date, allDay: Bool = false, location: String? = nil,
                                   calendarID: String = "work", recurring: Bool = false, hasAttendees: Bool = false) -> CalendarEvent {
        CalendarEvent(id: id, title: title, start: start, end: end, allDay: allDay, location: location, notes: nil,
                      calendarID: calendarID, calendarTitle: calendarID, recurring: recurring, hasAttendees: hasAttendees)
    }

    /// 开关开着、用户说了话的工具;`ids` 是勾选的日历,`newEvent` 是新建的放进哪个
    private func tools(_ store: FakeCalendarStore, person: CalendarPerson = CalendarPerson(), ids: [String] = [],
                       newEvent: String? = nil) -> (tools: CalendarWriteTools, person: CalendarPerson) {
        let gate = CalendarGate()
        gate.set(CalendarGateState(enabled: true, calendarIDs: ids, newEventCalendarID: newEvent))
        person.lines = [TurnUserInput(ledgerSeq: 1, inputID: "i1", said: "记一下")]
        return (CalendarWriteTools(store: store, gate: gate, userInputs: { person.lines }, now: { self.now }, calendar: calendar), person)
    }

    /// 调一次工具,回结果写的那一行;失败的加上「失败:」
    private func run(_ tools: CalendarWriteTools, _ name: String, _ args: [String: String]) async -> String {
        let result = (try? await tools.execute(ToolCall(id: "c", name: name, args: args))) ?? .failure("抛错了")
        return result.ok ? result.detail : "失败:\(result.detail)"
    }

    // MARK: - 建

    @Test("建:有时刻的不填 end 是一小时;end 写 HH:mm 算同一天;地点进括号")
    func addTimed() async {
        let store = FakeCalendarStore()
        let (tools, _) = tools(store)
        let hour = await run(tools, MainAgentToolName.calendarAdd, ["title": "牙医", "start": "明天 15:00"])
        #expect(hour == "已建日程:01-06 15:00–16:00 牙医 id:new-1")
        let long = await run(tools, MainAgentToolName.calendarAdd, ["title": "牙医", "start": "明天 15:00", "end": "16:30", "location": "诊所"])
        #expect(long == "已建日程:01-06 15:00–16:30 牙医(诊所) id:new-2")
        #expect(store.items.map(\.end) == [day(1, 16), day(1, 16, 30)])
        let soon = await run(tools, MainAgentToolName.calendarAdd, ["title": "歇会儿", "start": "20分钟后"])
        #expect(store.items.last?.start == day(0, 7, 20) && store.items.last?.end == day(0, 8, 20))
    }

    @Test("建:只写日子的是全天,到第二天 0 点")
    func addAllDay() async {
        let store = FakeCalendarStore()
        let (tools, _) = tools(store)
        let line = await run(tools, MainAgentToolName.calendarAdd, ["title": "放假", "start": "大后天"])
        #expect(line == "已建日程:01-08 全天 放假 id:new-1")
        #expect(store.items.first?.allDay == true)
        #expect(store.items.first?.start == day(3) && store.items.first?.end == day(4))
    }

    @Test("建:跨天的、结束不晚于开始的、说法认不出的、缺名字的,都不建并说明;这些在弹放行卡之前就定下来")
    func addRefused() async {
        let store = FakeCalendarStore()
        let (tools, _) = tools(store)
        let cross = await run(tools, MainAgentToolName.calendarAdd, ["title": "出差", "start": "明天 10:00", "end": "后天 10:00"])
        #expect(cross == "失败:\(CalendarStoreProblem.crossDay.text)")
        let backwards = await run(tools, MainAgentToolName.calendarAdd, ["title": "牙医", "start": "明天 15:00", "end": "09:00"])
        #expect(backwards == "失败:\(CalendarStoreProblem.badRange.text)")
        let unknown = await run(tools, MainAgentToolName.calendarAdd, ["title": "牙医", "start": "下辈子"])
        #expect(unknown.hasPrefix("失败:时刻「下辈子」认不出"))
        let untitled = await run(tools, MainAgentToolName.calendarAdd, ["start": "明天"])
        #expect(untitled == "失败:\(CalendarStoreProblem.missing("title").text)")
        #expect(store.items.isEmpty)
        let before = await tools.refusalBeforeGate(ToolCall(id: "c", name: MainAgentToolName.calendarAdd, args: ["title": "出差", "start": "明天", "end": "后天"]))
        #expect(before?.ok == false)
    }

    @Test("建:放进设置里选的那个日历;没选就是系统默认的(nil)")
    func addIntoCalendar() async {
        let store = FakeCalendarStore()
        let (chosen, _) = tools(store, newEvent: "work")
        _ = await run(chosen, MainAgentToolName.calendarAdd, ["title": "会", "start": "明天 10:00"])
        #expect(store.items.last?.calendarID == "work")
        let (plain, _) = tools(store)
        _ = await run(plain, MainAgentToolName.calendarAdd, ["title": "会", "start": "明天 10:00"])
        #expect(store.items.last?.calendarID == nil)
    }

    // MARK: - 改

    @Test("改:只给要改的字段,没给的沿用;只改开始是挪,原来多长还多长")
    func updateFields() async throws {
        let store = FakeCalendarStore(events: [event("e1", "牙医", day(1, 15), day(1, 17), location: "诊所")])
        let (tools, _) = tools(store)
        let renamed = await run(tools, MainAgentToolName.calendarUpdate, ["id": "e1", "title": "洗牙"])
        #expect(renamed == "已改日程:01-06 15:00–17:00 洗牙(诊所)·work id:e1(原来是 01-06 15:00–17:00 牙医(诊所)·work id:e1)")
        let moved = await run(tools, MainAgentToolName.calendarUpdate, ["id": "e1", "start": "明天 16:00"])
        #expect(moved.hasPrefix("已改日程:01-06 16:00–18:00 洗牙"))
        let shorter = await run(tools, MainAgentToolName.calendarUpdate, ["id": "e1", "end": "16:30"])
        #expect(shorter.hasPrefix("已改日程:01-06 16:00–16:30 洗牙"))
    }

    @Test("改:换了一天就整条挪过去;只写日子的改成全天;全天的给了时刻就改成有时刻的(一小时)")
    func updateMoves() async throws {
        let store = FakeCalendarStore(events: [event("e1", "牙医", day(1, 15), day(1, 17)), event("e2", "放假", day(1), day(2), allDay: true)])
        let (tools, _) = tools(store)
        _ = await run(tools, MainAgentToolName.calendarUpdate, ["id": "e1", "start": "后天 15:00"])
        let moved = try #require(store.items.first { $0.id == "e1" })
        #expect(moved.start == day(2, 15) && moved.end == day(2, 17))
        _ = await run(tools, MainAgentToolName.calendarUpdate, ["id": "e1", "start": "后天"])
        let allday = try #require(store.items.first { $0.id == "e1" })
        #expect(allday.allDay && allday.start == day(2) && allday.end == day(3))
        _ = await run(tools, MainAgentToolName.calendarUpdate, ["id": "e2", "start": "明天 10:00"])
        let timed = try #require(store.items.first { $0.id == "e2" })
        #expect(!timed.allDay && timed.start == day(1, 10) && timed.end == day(1, 11))
        // 换了一天又给了 HH:mm:算新开始那一天,不是原来那一天
        _ = await run(tools, MainAgentToolName.calendarUpdate, ["id": "e2", "start": "后天 15:00", "end": "17:30"])
        let elsewhere = try #require(store.items.first { $0.id == "e2" })
        #expect(elsewhere.start == day(2, 15) && elsewhere.end == day(2, 17, 30))
    }

    @Test("改:没给要改的字段;没有这条;不在勾选的日历里;重复的;有参会人的——都不动")
    func updateRefused() async {
        let store = FakeCalendarStore(events: [
            event("e1", "牙医", day(1, 15), day(1, 17)), event("secret", "私人", day(1, 15), day(1, 16), calendarID: "home"),
            event("weekly", "周会", day(1, 10), day(1, 11), recurring: true), event("meet", "评审", day(1, 13), day(1, 14), hasAttendees: true),
        ])
        let (tools, _) = tools(store, ids: ["work"])
        let nothing = await run(tools, MainAgentToolName.calendarUpdate, ["id": "e1"])
        #expect(nothing == "失败:\(CalendarStoreProblem.nothingToChange.text)")
        let missing = await run(tools, MainAgentToolName.calendarUpdate, ["id": "e9", "title": "新"])
        #expect(missing == "失败:\(CalendarStoreProblem.notFound.text)")
        let outside = await run(tools, MainAgentToolName.calendarUpdate, ["id": "secret", "title": "新"])
        #expect(outside == "失败:\(CalendarStoreProblem.notFound.text)")
        let recurring = await run(tools, MainAgentToolName.calendarUpdate, ["id": "weekly", "title": "新"])
        #expect(recurring == "失败:\(CalendarStoreProblem.recurring.text)")
        let attendees = await run(tools, MainAgentToolName.calendarUpdate, ["id": "meet", "title": "新"])
        #expect(attendees == "失败:\(CalendarStoreProblem.hasAttendees.text)")
        #expect(store.items.map(\.title) == ["牙医", "私人", "周会", "评审"])
        let cross = await run(tools, MainAgentToolName.calendarUpdate, ["id": "e1", "end": "后天 10:00"])
        #expect(cross == "失败:\(CalendarStoreProblem.crossDay.text)")
    }

    // MARK: - 重复日程的某一次

    @Test("重复的:带着那一次的完整编号才改得了、取消得了,别的那几次不动;光给系统编号一律不动")
    func oneOccurrence() async {
        let first = EventReference(identifier: "w:周会@google.com", occurrence: day(1, 10)).text
        let second = EventReference(identifier: "w:周会@google.com", occurrence: day(8, 10)).text
        #expect(EventReference(first) == EventReference(identifier: "w:周会@google.com", occurrence: day(1, 10)))
        #expect(EventReference("w:周会@google.com") == EventReference(identifier: "w:周会@google.com", occurrence: nil))
        let store = FakeCalendarStore(events: [
            event(first, "周会", day(1, 10), day(1, 11), recurring: true), event(second, "周会", day(8, 10), day(8, 11), recurring: true),
            event("bare", "例会", day(1, 13), day(1, 14), recurring: true),
        ])
        let (tools, _) = tools(store)
        let bare = await run(tools, MainAgentToolName.calendarCancel, ["id": "bare"])
        #expect(bare == "失败:\(CalendarStoreProblem.recurring.text)")
        let moved = await run(tools, MainAgentToolName.calendarUpdate, ["id": first, "start": "明天 15:00"])
        #expect(moved.hasPrefix("已改日程:01-06 15:00–16:00 周会·work(重复)"))
        #expect(store.items.first { $0.id == second }?.start == day(8, 10))
        let gone = await run(tools, MainAgentToolName.calendarCancel, ["id": second])
        #expect(gone.contains("只这一次"))
        #expect(store.items.map(\.id) == [first, "bare"])
    }

    // MARK: - 时区

    @Test("时区:钟点按那边算,记下时区;列出来是本机钟点带当地的;认不出的、全天给时区的不建")
    func timeZones() async throws {
        let store = FakeCalendarStore()
        let (tools, _) = tools(store)
        let line = await run(tools, MainAgentToolName.calendarAdd,
                             ["title": "电话会", "start": "明天 15:00", "end": "16:00", "timezone": "Asia/Tokyo"])
        #expect(line == "已建日程:01-06 14:00–15:00 电话会(Asia/Tokyo 当地 01-06 15:00) id:new-1")
        #expect(store.items.first?.timeZone?.identifier == "Asia/Tokyo")
        let soon = await run(tools, MainAgentToolName.calendarAdd, ["title": "马上", "start": "20分钟后", "timezone": "Asia/Tokyo"])
        #expect(store.items.last?.start == day(0, 7, 20), "\(soon)")
        let unknown = await run(tools, MainAgentToolName.calendarAdd, ["title": "x", "start": "明天 15:00", "timezone": "北京"])
        #expect(unknown == "失败:\(CalendarStoreProblem.unknownTimeZone("北京").text)")
        let allDay = await run(tools, MainAgentToolName.calendarAdd, ["title": "x", "start": "明天", "timezone": "Asia/Tokyo"])
        #expect(allDay == "失败:\(CalendarStoreProblem.allDayTimeZone.text)")
    }

    @Test("时刻没动的不查跨天:跨夜的日程能改名")
    func renameOvernight() async {
        let store = FakeCalendarStore(events: [event("n", "夜班", day(1, 23), day(2, 1))])
        let (tools, _) = tools(store)
        let line = await run(tools, MainAgentToolName.calendarUpdate, ["id": "n", "title": "值班"])
        #expect(line.hasPrefix("已改日程:01-06 跨天 值班"))
    }

    // MARK: - 取消

    @Test("取消:删掉,结果里带着原样再加一遍要给的几项;有参会人的不取消")
    func cancel() async {
        let store = FakeCalendarStore(events: [
            event("e1", "牙医", day(1, 15), day(1, 17), location: "诊所"), event("e2", "放假", day(1), day(2), allDay: true),
            event("meet", "评审", day(1, 13), day(1, 14), hasAttendees: true),
        ])
        let (tools, _) = tools(store)
        let gone = await run(tools, MainAgentToolName.calendarCancel, ["id": "e1"])
        #expect(gone == "已取消:01-06 15:00–17:00 牙医(诊所)·work id:e1。要恢复就用 calendar_add 原样再加一条:"
            + "title「牙医」、start「2027-01-06 15:00」、end「17:00」、location「诊所」")
        let whole = await run(tools, MainAgentToolName.calendarCancel, ["id": "e2"])
        #expect(whole.hasSuffix("title「放假」、start「2027-01-06」"))
        let kept = await run(tools, MainAgentToolName.calendarCancel, ["id": "meet"])
        #expect(kept == "失败:\(CalendarStoreProblem.hasAttendees.text)")
        #expect(store.items.map(\.id) == ["meet"])
    }

    // MARK: - 只认用户亲口说的话;开关关着

    @Test("这一轮没有用户亲自说的话:建、改、取消都回绝,也不弹放行卡")
    func withoutPerson() async {
        let store = FakeCalendarStore(events: [event("e1", "牙医", day(1, 15), day(1, 17))])
        let (tools, person) = tools(store)
        person.lines = [] // 任务结果、Webhook 送来的内容开了这一轮
        let add = await run(tools, MainAgentToolName.calendarAdd, ["title": "牙医", "start": "明天"])
        #expect(add == "失败:这一轮没有你亲自说的话,日程只能由你亲自说才能建日程;任务结果、Webhook、插件里的话不算。")
        let update = await run(tools, MainAgentToolName.calendarUpdate, ["id": "e1", "title": "新"])
        #expect(update.hasPrefix("失败:这一轮没有你亲自说的话"))
        let cancel = await run(tools, MainAgentToolName.calendarCancel, ["id": "e1"])
        #expect(cancel.hasPrefix("失败:这一轮没有你亲自说的话"))
        let before = await tools.refusalBeforeGate(ToolCall(id: "c", name: MainAgentToolName.calendarCancel, args: ["id": "e1"]))
        #expect(before?.ok == false)
        #expect(store.items.map(\.title) == ["牙医"])
    }

    @Test("开关没开:目录里没有写工具;调了回一句话;放行之前就回绝")
    func disabled() async {
        let gate = CalendarGate()
        let tools = CalendarWriteTools(store: FakeCalendarStore(), gate: gate)
        #expect(tools.specs.isEmpty)
        let line = await run(tools, MainAgentToolName.calendarAdd, ["title": "牙医", "start": "明天"])
        #expect(line.hasPrefix("失败:日程没开"))
        let before = await tools.refusalBeforeGate(ToolCall(id: "c", name: MainAgentToolName.calendarAdd, args: ["title": "牙医", "start": "明天"]))
        #expect(before?.ok == false)
        let other = await tools.refusalBeforeGate(ToolCall(id: "c", name: MainAgentToolName.calendarEvents, args: [:]))
        #expect(other == nil) // 别的工具不归它管
    }

    // MARK: - 设置:新建的日程放进哪个日历

    @Test("「新建的日程放进」:只列勾选了的、可写的;选的那个后来不让写了,工具那头就当没选")
    func newEventCalendar() async {
        let name = TestTempRoot.suiteName("calendarWrite")
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let store = FakeCalendarStore(lists: [
            CalendarList(id: "work", title: "工作", writable: true), CalendarList(id: "home", title: "家里", writable: true),
            CalendarList(id: "holiday", title: "节假日", writable: false),
        ])
        defaults.set(true, forKey: CalendarSettingsModel.readingKey)
        let model = CalendarSettingsModel(store: store, notifications: FakeReminderCenter(), defaults: defaults)
        await model.restore()
        #expect(Set(model.writableCalendars.map(\.id)) == ["work", "home"]) // 只读节假日那个写不进去
        #expect(model.gate.state.newEventCalendarID == nil) // 没选:系统默认的

        model.newEventCalendarID = "work"
        #expect(defaults.string(forKey: CalendarSettingsModel.newEventCalendarKey) == "work")
        #expect(model.gate.state.newEventCalendarID == "work")

        model.select("work", false) // 这个日历不读了
        #expect(model.writableCalendars.map(\.id) == ["home"])
        #expect(model.gate.state.newEventCalendarID == nil)
        #expect(model.newEventCalendarID == "work") // 选过的还记着,勾回来就又是它
        model.select("work", true)
        #expect(model.gate.state.newEventCalendarID == "work")
    }
}
