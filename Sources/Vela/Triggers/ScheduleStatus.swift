import Foundation

/// 一条定时此刻的样子(定时工具与设置页同一套说法,ADR-0046)
enum ScheduleStatus {
    /// 只是给用户看的记号,不是安全边界
    static func author(_ item: ScheduleTrigger) -> String {
        item.isBuiltin ? "内置的,只能改时刻、暂停" : item.byAgent ? "Vela 建的或改过" : "用户写的"
    }

    /// 一次性的已经完了:处理过(发出或错过作罢),或时刻过了
    static func isFinished(_ item: ScheduleTrigger, history: ScheduleHistory?, now: Date, calendar: Calendar) -> Bool {
        item.spec.isOnce && (history?.lastFired != nil || item.spec.nextSlot(after: now, calendar: calendar) == nil)
    }

    /// 「已结束」「已暂停」或「下次 …」,响过的另有「上次 …」;错过太久没响的一次性项和响过的分开说
    static func parts(_ item: ScheduleTrigger, history: ScheduleHistory?, now: Date, calendar: Calendar) -> [String] {
        let state = if isFinished(item, history: history, now: now, calendar: calendar) {
            history?.lastFired != nil && history?.lastRang == nil ? "已结束(错过了,没响)" : "已结束"
        } else if item.paused {
            "已暂停"
        } else if let next = item.spec.nextSlot(after: now, calendar: calendar) {
            "下次 \(stamp(next, calendar: calendar))"
        } else {
            "已结束"
        }
        return [state] + (history?.lastRang.map { ["上次 \(stamp($0, calendar: calendar))"] } ?? [])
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
