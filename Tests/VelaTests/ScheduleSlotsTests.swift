import Foundation
import Testing
@testable import Vela

/// 时间表上的点:每天 / 每周几、每隔 N 分钟、夏令时
@Suite("ScheduleSlots", .timeLimit(.minutes(1)))
struct ScheduleSlotsTests {
    private func calendar(_ zone: String) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: zone)!
        return calendar
    }

    private func date(_ text: String) -> Date {
        ISO8601DateFormatter().date(from: text)!
    }

    private let shanghai = "Asia/Shanghai"

    @Test("每天 09:00:下一个点严格在后;最近一个点含恰好到点")
    func daily() {
        let spec = ScheduleSpec.daily(hour: 9, minute: 0, weekdays: [])
        let cal = calendar(shanghai)
        #expect(spec.nextSlot(after: date("2026-12-14T00:59:59Z"), calendar: cal) == date("2026-12-14T01:00:00Z"))
        #expect(spec.nextSlot(after: date("2026-12-14T01:00:00Z"), calendar: cal) == date("2026-12-15T01:00:00Z"))
        #expect(spec.latestSlot(atOrBefore: date("2026-12-14T01:00:00Z"), calendar: cal) == date("2026-12-14T01:00:00Z"))
        #expect(spec.latestSlot(atOrBefore: date("2026-12-14T00:59:59Z"), calendar: cal) == date("2026-12-13T01:00:00Z"))
    }

    @Test("只在周一、周五:跳过别的日子(2026-12-14 是周一)")
    func weekdays() {
        let spec = ScheduleSpec.daily(hour: 9, minute: 30, weekdays: [1, 5])
        let cal = calendar(shanghai)
        #expect(spec.nextSlot(after: date("2026-12-14T02:00:00Z"), calendar: cal) == date("2026-12-18T01:30:00Z"))
        #expect(spec.latestSlot(atOrBefore: date("2026-12-17T00:00:00Z"), calendar: cal) == date("2026-12-14T01:30:00Z"))
        // 只在周日
        let sunday = ScheduleSpec.daily(hour: 9, minute: 30, weekdays: [7])
        #expect(sunday.nextSlot(after: date("2026-12-14T02:00:00Z"), calendar: cal) == date("2026-12-20T01:30:00Z"))
    }

    @Test("每隔 N 分钟:按 UTC 1970 起算对齐")
    func every() {
        let spec = ScheduleSpec.every(minutes: 30)
        let cal = calendar(shanghai)
        #expect(spec.nextSlot(after: date("2026-12-14T01:10:00Z"), calendar: cal) == date("2026-12-14T01:30:00Z"))
        #expect(spec.nextSlot(after: date("2026-12-14T01:30:00Z"), calendar: cal) == date("2026-12-14T02:00:00Z"))
        #expect(spec.latestSlot(atOrBefore: date("2026-12-14T01:30:00Z"), calendar: cal) == date("2026-12-14T01:30:00Z"))
        #expect(spec.latestSlot(atOrBefore: date("2026-12-14T01:29:59Z"), calendar: cal) == date("2026-12-14T01:00:00Z"))
    }

    @Test("夏令时:跳过的 02:30 取其后第一个存在的时刻;重复的 01:30 只算第一次")
    func daylightSaving() {
        let cal = calendar("America/New_York")
        // 2026-03-08 02:00 EST 跳到 03:00 EDT
        let skipped = ScheduleSpec.daily(hour: 2, minute: 30, weekdays: [])
        let spring = skipped.nextSlot(after: date("2026-03-08T05:00:00Z"), calendar: cal)!  // 当地 00:00
        #expect(spring == date("2026-03-08T07:00:00Z"))  // 当地 03:00 EDT
        // 2026-11-01 02:00 EDT 退回 01:00 EST:01:30 出现两次
        let repeated = ScheduleSpec.daily(hour: 1, minute: 30, weekdays: [])
        let fall = repeated.nextSlot(after: date("2026-11-01T04:00:00Z"), calendar: cal)!  // 当地 00:00 EDT
        #expect(fall == date("2026-11-01T05:30:00Z"))  // 第一次 01:30 EDT
        #expect(repeated.nextSlot(after: fall, calendar: cal)! == date("2026-11-02T06:30:00Z"))  // 第二次不算,到次日
    }

    @Test("夏令时回拨日:往回找落在第二次 01:30 上也归一到第一次,不会算两个点")
    func repeatedTimeLatest() {
        let cal = calendar("America/New_York")
        let repeated = ScheduleSpec.daily(hour: 1, minute: 30, weekdays: [])
        for now in ["2026-11-01T06:15:00Z", "2026-11-01T06:45:00Z", "2026-11-01T09:00:00Z"] {
            #expect(repeated.latestSlot(atOrBefore: date(now), calendar: cal) == date("2026-11-01T05:30:00Z"), "\(now)")
        }
        let weekday = ScheduleSpec.daily(hour: 1, minute: 30, weekdays: [7])  // 2026-11-01 是周日
        #expect(weekday.latestSlot(atOrBefore: date("2026-11-01T06:45:00Z"), calendar: cal) == date("2026-11-01T05:30:00Z"))
    }

    @Test("指纹:时间表一样指纹一样(星期顺序无关),改了就变")
    func fingerprint() {
        #expect(ScheduleSpec.daily(hour: 9, minute: 0, weekdays: [5, 1]).fingerprint == "at 09:00 on 1,5")
        #expect(ScheduleSpec.daily(hour: 9, minute: 0, weekdays: []).fingerprint == "at 09:00")
        #expect(ScheduleSpec.every(minutes: 90).fingerprint == "every 90m")
    }
}
