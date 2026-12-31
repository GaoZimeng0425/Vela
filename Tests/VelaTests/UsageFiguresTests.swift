import Foundation
import Session
import Testing
@testable import Vela

@Suite("用量页的数字", .timeLimit(.minutes(1)))
struct UsageFiguresTests {
    @Test("上一段没攒满就不比:只多出一两天的数,比出来是假的几倍")
    func comparesOnlyFullSpans() throws {
        let now = Date()
        func change(daysKept: Int) throws -> Double? {
            let rows = try (0..<daysKept).map { ago in
                let date = try #require(Calendar.current.date(byAdding: .day, value: -ago, to: now))
                return UsageRow(day: UsageRow.day(of: date), model: "a", use: .dialogue,
                                tally: UsageTally(requests: 1, unreported: 0, input: 100, output: 0, cachedInput: 0, cacheReportedInput: 0))
            }
            return UsageFigures(rows: rows, span: 7, now: now).totalChange
        }
        #expect(try change(daysKept: 8) == nil)
        #expect(try change(daysKept: 14) == 0)
    }
}
