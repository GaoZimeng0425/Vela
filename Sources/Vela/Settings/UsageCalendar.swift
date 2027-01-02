import Foundation
import Session

/// 一年的日历(ADR-0071 第 9 条):一周一列、最后一列是本周,格子按这一年里最多的那天分四档。只算不画
struct UsageCalendar {
    static let weeks = 52
    static let levels = 4

    struct Cell: Identifiable {
        let date: Date
        let total: Int
        /// nil = 还没开始记账,不知道用了没有;0 = 记着账、这天没用
        let level: Int?

        var id: Date { date }
    }

    /// 旧 → 新,每列从一周的头一天起;本周还没到的日子不出格子
    let columns: [[Cell]]
    /// 账里最早的一天
    let since: Date?
    let used: Int
    let total: Int

    init(rows: [UsageRow], now: Date = Date(), calendar: Calendar = .current) {
        let totals = Dictionary(rows.map { ($0.day, $0.tally.total) }, uniquingKeysWith: +)
        let first = totals.keys.min()
        let today = calendar.startOfDay(for: now)
        let intoWeek = (calendar.component(.weekday, from: today) - calendar.firstWeekday + 7) % 7
        let count = (Self.weeks - 1) * 7 + intoWeek + 1
        let days = (0..<count).reversed().compactMap { calendar.date(byAdding: .day, value: -$0, to: today) }
            .map { (date: $0, key: UsageRow.day(of: $0, in: calendar.timeZone)) }
        let shown = days.map { totals[$0.key] ?? 0 }
        let peak = max(shown.max() ?? 0, 1)
        let cells = zip(days, shown).map { day, total in
            let recorded = first.map { day.key >= $0 } ?? false
            // 向上取整:用过一点点的也和没用的分得开
            return Cell(date: day.date, total: total, level: recorded ? (total * Self.levels + peak - 1) / peak : nil)
        }
        columns = stride(from: 0, to: cells.count, by: 7).map { Array(cells[$0..<min($0 + 7, cells.count)]) }
        since = first.flatMap { first in days.first { $0.key >= first }?.date }
        used = shown.filter { $0 > 0 }.count
        self.total = shown.reduce(0, +)
    }
}
