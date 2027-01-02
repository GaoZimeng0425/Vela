import Foundation

/// 待办的重复(ADR-0056「面板里打字」一节):每天 / 工作日 / 每周 / 每月
struct TodoRepeat: Codable, Equatable, Sendable {
    enum Unit: String, Codable, Sendable, CaseIterable {
        case day
        case weekday
        case week
        case month

        var label: String {
            switch self {
            case .day: "每天"
            case .weekday: "工作日"
            case .week: "每周"
            case .month: "每月"
            }
        }

        /// 中文与英文都认
        init?(accepting text: String) {
            let lowered = text.lowercased()
            guard let matched = Self.allCases.first(where: { $0.rawValue == lowered || $0.label == text }) else { return nil }
            self = matched
        }
    }

    var unit: Unit
    /// 每月的几号。第一次勾掉时从到期日记下,免得 31 号经过 2 月之后一直停在 28 号
    var monthDay: Int?

    init(_ unit: Unit, monthDay: Int? = nil) {
        self.unit = unit
        self.monthDay = monthDay
    }

    /// 最多往后数多少步(按天约 27 年),到了就停在那儿
    private static let maxSteps = 10_000

    /// 下一次的到期:从 `base`(这一次的到期)往后数,至少一步,并且落在勾掉那天之后——
    /// 拖了几天才勾掉,不会补出一串已经过期的
    func next(after base: Date, completedAt: Date, calendar: Calendar) -> Date {
        let completedDay = calendar.startOfDay(for: completedAt)
        var result = base
        for step in 1...Self.maxSteps {
            guard let candidate = candidate(base, step: step, calendar: calendar) else { break }
            result = candidate
            if calendar.startOfDay(for: candidate) > completedDay, unit != .weekday || !calendar.isDateInWeekend(candidate) { break }
        }
        return result
    }

    /// 记下每月几号(别的单位原样)
    func anchored(to due: Date, calendar: Calendar) -> TodoRepeat {
        guard unit == .month, monthDay == nil else { return self }
        return TodoRepeat(unit, monthDay: calendar.component(.day, from: due))
    }

    private func candidate(_ base: Date, step: Int, calendar: Calendar) -> Date? {
        switch unit {
        case .day, .weekday: return calendar.date(byAdding: .day, value: step, to: base)
        case .week: return calendar.date(byAdding: .day, value: 7 * step, to: base)
        case .month:
            guard let shifted = calendar.date(byAdding: .month, value: step, to: base),
                  let days = calendar.range(of: .day, in: .month, for: shifted) else { return nil }
            let wanted = min(monthDay ?? calendar.component(.day, from: base), days.count)
            return calendar.date(byAdding: .day, value: wanted - calendar.component(.day, from: shifted), to: shifted)
        }
    }
}
