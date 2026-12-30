import Foundation

/// 到期说法由程序换算(ADR-0052,不让模型算日子):收「今天 / 明天 / 后天 / 大后天 / 周X / 下周X / N 天后 / 1月10日 / N 分钟后」
/// 加可选时刻(「明天 18:30」「1月10日 14:00」),也收 `2027-01-05` 与 `2027-01-05 09:00`。日期与时刻都用注入的日历(本机时区)
/// 与「现在」算。认不出的返回 nil,工具把原话回给模型并说明认法
enum TodoDue {
    /// 换算出的一天:到期时刻,带没带时刻(只有日期时是那天 0 点)
    struct Parsed: Equatable, Sendable {
        let date: Date
        let hasTime: Bool
    }

    /// 「今天」「明天」「后天」→ 往后几天
    private static let relative = ["今天": 0, "明天": 1, "后天": 2, "大后天": 3]

    /// 周几的汉字 → `Calendar.weekday`(1 = 周日)
    private static let weekdays = ["一": 2, "二": 3, "三": 4, "四": 5, "五": 6, "六": 7, "日": 1, "天": 1]

    static func parse(_ text: String, now: Date, calendar: Calendar) -> Parsed? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        // 「20分钟后」是从现在起算的一段,不是某一天
        if let minutes = minutesFromNow(trimmed.split(whereSeparator: \.isWhitespace).joined()),
           let date = calendar.date(byAdding: .minute, value: minutes, to: now) {
            return Parsed(date: date, hasTime: true)
        }
        let (dayPart, time) = splitTime(trimmed)
        guard let day = day(of: dayPart, now: now, calendar: calendar) else { return nil }
        guard let (hour, minute) = time else { return Parsed(date: day, hasTime: false) }
        guard let stamped = calendar.date(bySettingHour: hour, minute: minute, second: 0, of: day) else { return nil }
        return Parsed(date: stamped, hasTime: true)
    }

    /// 说法尾部带不带时刻(HH:mm,24 小时制):「明天 18:30」→(「明天」,(18,30))。只有恰好两段、
    /// 后一段是合法时刻才当带时刻,否则整串当日期说法去认
    private static func splitTime(_ text: String) -> (day: String, time: (hour: Int, minute: Int)?) {
        let parts = text.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count == 2 else { return (text, nil) }
        let pieces = parts[1].split(separator: ":")
        guard pieces.count == 2, pieces[0].count <= 2, pieces[1].count == 2,
              let hour = Int(pieces[0]), let minute = Int(pieces[1]), (0...23).contains(hour), (0...59).contains(minute)
        else { return (text, nil) }
        return (String(parts[0]), (hour, minute))
    }

    /// 日期那一段:相对词、N 天后、周几、几月几日、绝对日期
    private static func day(of text: String, now: Date, calendar: Calendar) -> Date? {
        let compact = text.split(whereSeparator: \.isWhitespace).joined()
        if let offset = relative[compact] {
            return calendar.date(byAdding: .day, value: offset, to: calendar.startOfDay(for: now))
        }
        if let days = afterDays(compact) {
            return calendar.date(byAdding: .day, value: days, to: calendar.startOfDay(for: now))
        }
        if let weekday = weekdayTarget(compact) {
            return weekdayDate(weekday.target, nextWeek: weekday.nextWeek, now: now, calendar: calendar)
        }
        if let date = monthDay(compact, now: now, calendar: calendar) { return date }
        return isoDate(compact, calendar: calendar)
    }

    /// 「20分钟后」「20 分钟后」→ 20(1 到 1440;带符号的、全角数字为 nil)。日程与待办共用(ADR-0055)
    static func minutesFromNow(_ compact: String) -> Int? {
        guard compact.hasSuffix("分钟后") else { return nil }
        let digits = compact.dropLast(3)
        guard !digits.isEmpty, digits.count <= 4, digits.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        guard let minutes = Int(digits), (1...1440).contains(minutes) else { return nil }
        return minutes
    }

    /// 「1月10日」「12月5号」「1月10」:今年的这一天,已经过了就是明年。没有这一天(2月30日)为 nil
    private static func monthDay(_ text: String, now: Date, calendar: Calendar) -> Date? {
        let parts = text.split(separator: "月", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, parts[0].count <= 2, parts[0].allSatisfy({ $0.isASCII && $0.isNumber }),
              let month = Int(parts[0]) else { return nil }
        var dayText = parts[1]
        if dayText.hasSuffix("日") || dayText.hasSuffix("号") { dayText = dayText.dropLast() }
        guard !dayText.isEmpty, dayText.count <= 2, dayText.allSatisfy({ $0.isASCII && $0.isNumber }), let day = Int(dayText) else { return nil }
        let year = calendar.component(.year, from: now)
        // 拿正午比:「过了」按天算,今天这一天不算过
        let noonOfToday = calendar.date(bySettingHour: 12, minute: 0, second: 0, of: now) ?? now
        // 「2月30日」「13月1日」拼日期时会被顺到下个月:拼回来的年月日对不上,就是没有这一天
        let candidates = [year, year + 1].compactMap { year -> Date? in
            guard let date = calendar.date(from: DateComponents(year: year, month: month, day: day, hour: 12)) else { return nil }
            let parts = calendar.dateComponents([.year, .month, .day], from: date)
            return parts.year == year && parts.month == month && parts.day == day ? date : nil
        }
        return candidates.first { $0 >= noonOfToday }.map { calendar.startOfDay(for: $0) }
    }

    /// 「3天后」「3 天后」→ 3;带符号的「-3天后」「+3天后」、全角数字为 nil(0 天后也算,就是今天)
    private static func afterDays(_ text: String) -> Int? {
        guard text.hasSuffix("天后") else { return nil }
        let digits = text.dropLast(2)
        guard !digits.isEmpty, digits.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        return Int(digits)
    }

    /// 「周三」「星期三」「礼拜三」「下周三」→ 周几与是不是下周
    private static func weekdayTarget(_ text: String) -> (target: Int, nextWeek: Bool)? {
        var rest = Substring(text)
        var nextWeek = false
        if rest.hasPrefix("下") {
            nextWeek = true
            rest = rest.dropFirst()
        }
        for head in ["周", "星期", "礼拜"] where rest.hasPrefix(head) {
            guard let digit = rest.dropFirst(head.count).first, rest.count == head.count + 1,
                  let weekday = weekdays[String(digit)] else { return nil }
            return (weekday, nextWeek)
        }
        return nil
    }

    /// 周几落到哪天:「周三」是今天或之后第一个周三(说当天就算当天);「下周三」固定按周一为一周的第一天算——
    /// 下个周一,再数到目标周几(周日说「下周三」是 +3 天,不随日历的周起点漂)
    private static func weekdayDate(_ target: Int, nextWeek: Bool, now: Date, calendar: Calendar) -> Date? {
        let today = calendar.startOfDay(for: now)
        if nextWeek {
            // 下个周一(weekday = 2;今天就是周一则 +7),再往目标周几数
            let toMonday = (2 - calendar.component(.weekday, from: today) + 7) % 7
            guard let monday = calendar.date(byAdding: .day, value: toMonday == 0 ? 7 : toMonday, to: today) else { return nil }
            return calendar.date(byAdding: .day, value: (target - 2 + 7) % 7, to: monday)
        }
        let offset = (target - calendar.component(.weekday, from: today) + 7) % 7
        return calendar.date(byAdding: .day, value: offset, to: today)
    }

    /// `2027-01-05`(公历、不宽松:`2026-02-30` 不滚进 3 月),时区随注入的日历
    private static func isoDate(_ text: String, calendar: Calendar) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.isLenient = false
        return formatter.date(from: text).map(calendar.startOfDay(for:))
    }

    /// 到期说给人听:今天 / 明天 / 后天 / M月d日(跨年带年),带时刻再加 HH:mm
    static func describe(_ due: Date, hasTime: Bool, now: Date, calendar: Calendar) -> String {
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: now), to: calendar.startOfDay(for: due)).day ?? 0
        let day: String
        switch days {
        case 0: day = "今天"
        case 1: day = "明天"
        case 2: day = "后天"
        default:
            let parts = calendar.dateComponents([.year, .month, .day], from: due)
            let nowYear = calendar.component(.year, from: now)
            day = parts.year == nowYear ? "\(parts.month!)月\(parts.day!)日" : "\(parts.year!)年\(parts.month!)月\(parts.day!)日"
        }
        guard hasTime else { return day }
        let time = calendar.dateComponents([.hour, .minute], from: due)
        return day + String(format: " %02d:%02d", time.hour ?? 0, time.minute ?? 0)
    }
}
