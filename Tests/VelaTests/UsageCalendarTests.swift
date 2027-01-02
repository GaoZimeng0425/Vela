import Foundation
import Session
import Testing
@testable import Vela

@Suite("用量:一年的日历", .timeLimit(.minutes(5)))
struct UsageCalendarTests {
    @Test("最后一格是今天;记账之前与没用过分得开;档按最多的那天分")
    func cells() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "Asia/Shanghai"))
        calendar.firstWeekday = 2
        // 2027-01-06 是周三
        let now = try #require(calendar.date(from: DateComponents(year: 2027, month: 1, day: 6, hour: 10)))
        func row(_ day: String, _ tokens: Int) -> UsageRow {
            UsageRow(day: day, model: "m", use: .dialogue,
                     tally: UsageTally(requests: 1, unreported: 0, input: tokens, output: 0, cachedInput: 0, cacheReportedInput: 0))
        }
        let year = UsageCalendar(rows: [row("2027-01-04", 1_000), row("2027-01-06", 10)], now: now, calendar: calendar)
        #expect(year.columns.count == UsageCalendar.weeks)
        #expect(year.columns.last?.map(\.level) == [4, 0, 1])
        #expect(year.columns.dropLast().allSatisfy { $0.count == 7 && $0.allSatisfy { $0.level == nil } })
        #expect(year.used == 2 && year.total == 1_010)
    }
}
