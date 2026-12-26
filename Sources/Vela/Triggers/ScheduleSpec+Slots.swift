import Foundation

/// 时间表上的「点」(slot):每个定时项按时间表到点的那些时刻。
/// - 每天 / 每周几的 HH:mm:按给定日历(含时区)算;夏令时跳过的时刻取其后第一个存在的时刻;
///   夏令时偏移不是整小时的时区(如澳洲 Lord Howe 岛,只拨半小时)也一样,跳过与重复以 Foundation 的日历计算为准;
///   回拨日 HH:mm 出现两次时一天只算第一次——往后找落在两次之间、往回找落在第二次上,都归到(或跳过)这一天的第一次。
/// - 一次性的:就那一个点,过了就没有下一个(跳过与重复的时刻同上)。
/// - 每隔 N 分钟:从 1970-01-01 00:00 UTC 起每 N 分钟一个点(按绝对时间,不随夏令时与时区变)。
///   所以在半小时、45 分钟偏移的时区(如 UTC+5:30),every 60m 落在当地的 :30,不在整点。
extension ScheduleSpec {
    /// 严格晚于 date 的下一个点
    func nextSlot(after date: Date, calendar: Calendar) -> Date? {
        switch self {
        case .once(let day, let hour, let minute):
            return Self.instant(day, hour, minute, calendar).flatMap { $0 > date ? $0 : nil }
        case .every(let minutes):
            let step = TimeInterval(minutes * 60)
            return Date(timeIntervalSince1970: (date.timeIntervalSince1970 / step).rounded(.down) * step + step)
        case .daily(let hour, let minute, let weekdays):
            var cursor = date
            for _ in 0..<9 { // 一周内必有一个合格的日子;多走两步兜夏令时
                guard let candidate = calendar.nextDate(after: cursor, matching: Self.components(hour, minute),
                                                        matchingPolicy: .nextTime, repeatedTimePolicy: .first) else { return nil }
                // 不是当天第一次的候选(回拨日两次之间往后找到的第二次)跳过:第一次已经在 date 之前
                if Self.allows(weekdays, candidate, calendar),
                   Self.firstOnSameDay(candidate, hour, minute, calendar) == candidate { return candidate }
                cursor = candidate
            }
            return nil
        }
    }

    /// 不晚于 date 的最近一个点
    func latestSlot(atOrBefore date: Date, calendar: Calendar) -> Date? {
        switch self {
        case .once(let day, let hour, let minute):
            return Self.instant(day, hour, minute, calendar).flatMap { $0 <= date ? $0 : nil }
        case .every(let minutes):
            let step = TimeInterval(minutes * 60)
            return Date(timeIntervalSince1970: (date.timeIntervalSince1970 / step).rounded(.down) * step)
        case .daily(let hour, let minute, let weekdays):
            // 往回找:从 date 之后一点点起倒着找,date 本身恰好是点时也算
            var cursor = date.addingTimeInterval(0.001)
            for _ in 0..<9 {
                guard let candidate = calendar.nextDate(after: cursor, matching: Self.components(hour, minute),
                                                        matchingPolicy: .nextTime, repeatedTimePolicy: .first,
                                                        direction: .backward) else { return nil }
                if candidate <= date, Self.allows(weekdays, candidate, calendar) {
                    // 往回找可能落在回拨日的第二次上:归一到这一天的第一次(与 nextSlot 同一个点),否则两次各算一个点、发两遍
                    return Self.firstOnSameDay(candidate, hour, minute, calendar)
                }
                cursor = candidate
            }
            return nil
        }
    }

    /// 写进状态文件的指纹:时间表改了就当新的一项(不补改之前的点)
    var fingerprint: String {
        switch self {
        case .every(let minutes): "every \(minutes)m"
        case .once(let day, let hour, let minute): String(format: "once %@ %02d:%02d", day.text, hour, minute)
        case .daily(let hour, let minute, let weekdays):
            String(format: "at %02d:%02d", hour, minute)
                + (weekdays.isEmpty ? "" : " on " + weekdays.sorted().map(String.init).joined(separator: ","))
        }
    }

    /// 那一天 HH:mm 的时刻(第一次)
    private static func instant(_ day: ScheduleDay, _ hour: Int, _ minute: Int, _ calendar: Calendar) -> Date? {
        let gregorian = ScheduleDay.gregorian(calendar.timeZone)
        guard let noon = gregorian.date(from: DateComponents(year: day.year, month: day.month, day: day.day, hour: 12)) else {
            return nil
        }
        return gregorian.nextDate(after: gregorian.startOfDay(for: noon).addingTimeInterval(-0.001), matching: components(hour, minute),
                                  matchingPolicy: .nextTime, repeatedTimePolicy: .first)
    }

    /// candidate 所在那一天里 HH:mm 的第一次(回拨日有两次;其余日子就是它自己)
    private static func firstOnSameDay(_ candidate: Date, _ hour: Int, _ minute: Int, _ calendar: Calendar) -> Date {
        let dayStart = calendar.startOfDay(for: candidate)
        guard let first = calendar.nextDate(after: dayStart.addingTimeInterval(-0.001), matching: components(hour, minute),
                                            matchingPolicy: .nextTime, repeatedTimePolicy: .first),
            first <= candidate, calendar.isDate(first, inSameDayAs: candidate) else { return candidate }
        return first
    }

    private static func components(_ hour: Int, _ minute: Int) -> DateComponents {
        DateComponents(hour: hour, minute: minute, second: 0)
    }

    /// 1 = 周一 … 7 = 周日;空 = 每天
    private static func allows(_ weekdays: Set<Int>, _ date: Date, _ calendar: Calendar) -> Bool {
        guard !weekdays.isEmpty else { return true }
        let weekday = calendar.component(.weekday, from: date) // 1 = 周日
        return weekdays.contains(weekday == 1 ? 7 : weekday - 1)
    }
}
