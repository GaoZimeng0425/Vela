import Foundation

/// 定时项的时间表(ADR-0024 4.10 第 3 条;写法 2026-12-14 拍板):
/// - `{"at": "09:00"}` 每天这个时刻;加 `"weekdays": [1, 2, 3, 4, 5]` 只在这几天(1 = 周一 … 7 = 周日);
/// - `{"every": "30m"}` 每隔一段时间(`m` 分钟 / `h` 小时),最少 5 分钟、最多 24 小时;
/// - `{"at": "15:00", "date": "2026-12-27"}` 只响这一次(ADR-0046)。
/// 时刻按本机当前时区算;到点怎么算、错过怎么补见定时源。
enum ScheduleSpec: Sendable, Equatable {
    /// 每天(weekdays 为空)或每周这几天的 hour:minute
    case daily(hour: Int, minute: Int, weekdays: Set<Int>)
    /// 每隔这么多分钟
    case every(minutes: Int)
    /// 只响一次:这一天的 hour:minute
    case once(ScheduleDay, hour: Int, minute: Int)

    var isOnce: Bool {
        if case .once = self { true } else { false }
    }

    /// 改时间时只给了时刻(读出来是不限周几的「每天」):沿用原来的周几或那一天;原来是每隔的就成每天。
    /// 要从限周几改成每天,把七天都写上
    func applied(over old: ScheduleSpec) -> ScheduleSpec {
        guard case .daily(let hour, let minute, let weekdays) = self, weekdays.isEmpty else { return self }
        return switch old {
        case .daily(_, _, let kept): .daily(hour: hour, minute: minute, weekdays: kept)
        case .once(let day, _, _): .once(day, hour: hour, minute: minute)
        case .every: self
        }
    }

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

/// 公历里的一天(本机时区)。用户的系统日历可能是别的历法,文件里的 date 一律按公历认
struct ScheduleDay: Sendable, Equatable {
    let year: Int
    let month: Int
    let day: Int

    init(year: Int, month: Int, day: Int) {
        self.year = year
        self.month = month
        self.day = day
    }

    /// date 在 calendar 的时区里是哪一天
    init(_ date: Date, calendar: Calendar) {
        let parts = Self.gregorian(calendar.timeZone).dateComponents([.year, .month, .day], from: date)
        self.init(year: parts.year ?? 1970, month: parts.month ?? 1, day: parts.day ?? 1)
    }

    /// "yyyy-MM-dd";写法不对或没有这一天(2 月 30 日)返回 nil
    init?(text: String) {
        let parts = text.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.map(\.count) == [4, 2, 2], parts.allSatisfy({ $0.allSatisfy { $0.isASCII && $0.isNumber } }),
              let year = Int(parts[0]), let month = Int(parts[1]), let day = Int(parts[2]), year > 0 else { return nil }
        let calendar = Self.gregorian(TimeZone(identifier: "UTC") ?? .current)
        guard let date = calendar.date(from: DateComponents(year: year, month: month, day: day, hour: 12)) else { return nil }
        self.init(year: year, month: month, day: day)
        guard ScheduleDay(date, calendar: calendar) == self else { return nil }
    }

    var text: String { String(format: "%04d-%02d-%02d", year, month, day) }

    static func gregorian(_ timeZone: TimeZone) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar
    }
}
