import Foundation
import Testing
@testable import Vela

/// 到期说法换算(ADR-0052):固定「现在」与时区的日历,不碰本机当前时间
@Suite("TodoDue", .timeLimit(.minutes(5)))
struct TodoDueTests {
    /// 2026-12-29(周二)16:00,东八区
    private var now: Date {
        var parts = DateComponents()
        parts.year = 2026
        parts.month = 12
        parts.day = 29
        parts.hour = 16
        return calendar.date(from: parts)!
    }

    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return calendar
    }

    private func day(_ year: Int, _ month: Int, _ day: Int, hour: Int = 0, minute: Int = 0) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
    }

    private func parse(_ text: String) -> TodoDue.Parsed? {
        TodoDue.parse(text, now: now, calendar: calendar)
    }

    @Test("「明天」:只有日期,不带时刻")
    func tomorrow() {
        #expect(parse("明天") == TodoDue.Parsed(date: day(2026, 12, 30), hasTime: false))
    }

    @Test("「周三 18:30」:周二说的周三,是明天那天带时刻")
    func weekdayWithTime() {
        #expect(parse("周三 18:30") == TodoDue.Parsed(date: day(2026, 12, 30, hour: 18, minute: 30), hasTime: true))
    }

    @Test("「下周五」:固定按周一为一周的第一天,落进下个周(跨年)")
    func nextWeek() {
        #expect(parse("下周五") == TodoDue.Parsed(date: day(2027, 1, 8), hasTime: false))
    }

    @Test("「下周X」不随日历的周起点漂:周日说「下周三」是 +3 天")
    func nextWeekFromSunday() {
        // 2027-01-03 是周日;周日起算会漂成 +10 天
        let sunday = calendar.date(from: DateComponents(year: 2027, month: 1, day: 3, hour: 10))!
        #expect(TodoDue.parse("下周三", now: sunday, calendar: calendar) == TodoDue.Parsed(date: day(2027, 1, 6), hasTime: false))
    }

    @Test("周一说「下周一」是 +7 天")
    func nextMondayFromMonday() {
        let monday = calendar.date(from: DateComponents(year: 2027, month: 1, day: 4, hour: 10))!
        #expect(TodoDue.parse("下周一", now: monday, calendar: calendar) == TodoDue.Parsed(date: day(2027, 1, 11), hasTime: false))
    }

    @Test("「N天后」只认非负整数:「-3天后」「+3天后」不认,原样回给模型")
    func afterDaysRejectsSigns() {
        #expect(parse("-3天后") == nil)
        #expect(parse("+3天后") == nil)
        #expect(parse("0天后") == TodoDue.Parsed(date: day(2026, 12, 29), hasTime: false))
    }

    @Test("「3 天后」:跨到下一年")
    func afterDays() {
        #expect(parse("3天后") == TodoDue.Parsed(date: day(2027, 1, 1), hasTime: false))
        #expect(parse("3 天后") == TodoDue.Parsed(date: day(2027, 1, 1), hasTime: false))
    }

    @Test("绝对日期:跨月;带时刻的")
    func absoluteDates() {
        #expect(parse("2027-02-05") == TodoDue.Parsed(date: day(2027, 2, 5), hasTime: false))
        #expect(parse("2027-01-05 09:00") == TodoDue.Parsed(date: day(2027, 1, 5, hour: 9), hasTime: true))
        #expect(parse("2026-02-30") == nil) // 不宽松:2 月 30 日不滚进 3 月
    }

    @Test("「周X」说当天就算当天")
    func weekdayToday() {
        // 2026-12-29 是周二
        #expect(parse("周二") == TodoDue.Parsed(date: day(2026, 12, 29), hasTime: false))
        #expect(parse("周日 09:05") == TodoDue.Parsed(date: day(2027, 1, 3, hour: 9, minute: 5), hasTime: true))
    }

    @Test("认不出的为 nil:「下辈子」「周五下午」(不带「下午」)")
    func unrecognized() {
        #expect(parse("下辈子") == nil)
        #expect(parse("周五下午") == nil)
        #expect(parse("") == nil)
    }

    @Test("时钟注入:换一个「现在」,「明天」跟着走")
    func injectedClock() {
        let newYearEve = calendar.date(from: DateComponents(year: 2026, month: 12, day: 31, hour: 8))!
        #expect(TodoDue.parse("明天", now: newYearEve, calendar: calendar) == TodoDue.Parsed(date: day(2027, 1, 1), hasTime: false))
    }

    @Test("说给人听:今天 / 明天 / M月d日 / 跨年带年 / 带时刻")
    func describe() {
        #expect(TodoDue.describe(day(2026, 12, 29), hasTime: false, now: now, calendar: calendar) == "今天")
        #expect(TodoDue.describe(day(2026, 12, 30, hour: 18, minute: 30), hasTime: true, now: now, calendar: calendar) == "明天 18:30")
        #expect(TodoDue.describe(day(2027, 2, 5), hasTime: false, now: now, calendar: calendar) == "2027年2月5日")
        #expect(TodoDue.describe(day(2027, 1, 1), hasTime: false, now: now, calendar: calendar) == "2027年1月1日")
    }
}
