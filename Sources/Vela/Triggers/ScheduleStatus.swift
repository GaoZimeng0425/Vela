import Foundation

/// 一条定时此刻的样子(定时工具与设置页同一套说法,ADR-0046)
enum ScheduleStatus {
    /// 「已暂停」「已结束」或「下次 …」,响过的另有「上次 …」
    static func parts(_ item: ScheduleTrigger, lastRang: Date?, now: Date, calendar: Calendar) -> [String] {
        let next = item.spec.nextSlot(after: now, calendar: calendar)
        let state = if item.paused {
            "已暂停"
        } else if let next {
            "下次 \(stamp(next, calendar: calendar))"
        } else {
            "已结束"
        }
        return [state] + (lastRang.map { ["上次 \(stamp($0, calendar: calendar))"] } ?? [])
    }

    /// 「2026-12-27(周日)09:00」
    static func stamp(_ date: Date, calendar: Calendar) -> String {
        let gregorian = ScheduleDay.gregorian(calendar.timeZone)
        let parts = gregorian.dateComponents([.hour, .minute, .weekday], from: date)
        let weekday = ["日", "一", "二", "三", "四", "五", "六"][(parts.weekday ?? 1) - 1]
        return "\(ScheduleDay(date, calendar: calendar).text)(周\(weekday))"
            + String(format: "%02d:%02d", parts.hour ?? 0, parts.minute ?? 0)
    }
}
