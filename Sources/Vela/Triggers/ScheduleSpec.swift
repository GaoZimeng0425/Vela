import Foundation

/// 定时项的时间表(ADR-0024 4.10 第 3 条;写法 2026-12-14 拍板):
/// - `{"at": "09:00"}` 每天这个时刻;加 `"weekdays": [1, 2, 3, 4, 5]` 只在这几天(1 = 周一 … 7 = 周日);
/// - `{"every": "30m"}` 每隔一段时间(`m` 分钟 / `h` 小时),最少 5 分钟、最多 24 小时。
/// 时刻按本机当前时区算;到点怎么算、错过怎么补见定时源。
enum ScheduleSpec: Sendable, Equatable {
    /// 每天(weekdays 为空)或每周这几天的 hour:minute
    case daily(hour: Int, minute: Int, weekdays: Set<Int>)
    /// 每隔这么多分钟
    case every(minutes: Int)

    static let minimumMinutes = 5
    static let maximumMinutes = 24 * 60

    /// "HH:mm"(24 小时制,两位小时可写一位)→ (时, 分);写法不对返回 nil
    static func time(_ text: String) -> (hour: Int, minute: Int)? {
        let parts = text.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, (1...2).contains(parts[0].count), parts[1].count == 2,
              parts.allSatisfy({ $0.allSatisfy(\.isASCII) && $0.allSatisfy(\.isNumber) }),
              let hour = Int(parts[0]), let minute = Int(parts[1]),
              (0...23).contains(hour), (0...59).contains(minute) else { return nil }
        return (hour, minute)
    }

    /// "30m" / "2h" → 分钟数;写法不对返回 nil(范围另查)
    static func interval(_ text: String) -> Int? {
        guard let unit = text.last, unit == "m" || unit == "h" else { return nil }
        let digits = text.dropLast()
        guard !digits.isEmpty, digits.count <= 5, digits.allSatisfy({ $0.isASCII && $0.isNumber }),
              let value = Int(digits) else { return nil }
        return unit == "h" ? value * 60 : value
    }
}
