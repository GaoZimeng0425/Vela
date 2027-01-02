import Foundation

/// 象限视图的四格(ADR-0065「象限与复盘」):重要 = 优先级高或中;紧急 = 过期、今明两天到期、或标了「今天做」
enum TodoQuadrant: CaseIterable, Sendable {
    case urgentImportant
    case important
    case urgent
    case neither

    var label: String {
        switch self {
        case .urgentImportant: "重要 · 紧急"
        case .important: "重要 · 不紧急"
        case .urgent: "不重要 · 紧急"
        case .neither: "不重要 · 不紧急"
        }
    }

    static func of(_ item: TodoItem, now: Date, calendar: Calendar) -> TodoQuadrant {
        let important = item.priority == .high || item.priority == .medium
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: now)) ?? now
        let urgent = item.doToday || TodoQuery.dueOnOrBefore(item, today: tomorrow, calendar: calendar)
        return switch (important, urgent) {
        case (true, true): .urgentImportant
        case (true, false): .important
        case (false, true): .urgent
        case (false, false): .neither
        }
    }
}

/// 复盘(只报事实,不评判):近 7 天与 30 天做完几条、近 7 天记了几条、现在过期几条,近 7 天做完的按天列
struct TodoReview: Equatable {
    struct Day: Equatable, Identifiable {
        let day: Date
        let items: [TodoItem]
        var id: Date { day }
    }

    let completedWeek: Int
    let completedMonth: Int
    let createdWeek: Int
    let overdue: Int
    /// 新的一天在前;那天没做完任何事的不列
    let days: [Day]

    init(_ book: TodoBook, now: Date, calendar: Calendar) {
        let today = calendar.startOfDay(for: now)
        let weekStart = calendar.date(byAdding: .day, value: -6, to: today) ?? today
        let monthStart = calendar.date(byAdding: .day, value: -29, to: today) ?? today
        let done = book.items.filter { $0.completedAt != nil }.sorted { ($0.completedAt ?? now) > ($1.completedAt ?? now) }
        let week = done.filter { ($0.completedAt ?? now) >= weekStart }
        completedWeek = week.count
        completedMonth = done.filter { ($0.completedAt ?? now) >= monthStart }.count
        createdWeek = book.items.filter { $0.createdAt >= weekStart }.count
        overdue = book.items.filter { !$0.isDone && TodoTools.overdue($0, now: now, calendar: calendar) }.count
        days = Dictionary(grouping: week) { calendar.startOfDay(for: $0.completedAt ?? now) }
            .sorted { $0.key > $1.key }
            .map { Day(day: $0.key, items: $0.value) }
    }
}
