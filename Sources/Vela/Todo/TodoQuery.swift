import Foundation

/// 三种看法的过滤与排序(ADR-0056 第 4 条):`todo_list` 工具与待办面板共用这一份纯函数,两处不会说两样。
/// 今天 = 到期在今天或已过期的、加标了「今天做」的(都要没做完);全部 = 没做完的;已完成 = 做完的。
/// 排序沿用 `TodoTools.overdue` 的口径:过期的排最前,再按到期早的,没到期的按编号;到期与优先级的文字
/// 在两处都走 `TodoDue.describe` 与 `TodoPriority.label` 现有的口径
enum TodoQuery {
    enum View: CaseIterable, Sendable {
        case today
        case all
        case done

        /// 对话里的写法(`todo_list` 的 view 参数)
        var label: String {
            switch self {
            case .today: "今天"
            case .all: "全部"
            case .done: "已完成"
            }
        }

        /// 「今天」「today」都认;认不出为 nil(不填是全部)
        init?(accepting text: String) {
            switch text {
            case "今天", "today": self = .today
            case "全部", "all": self = .all
            case "已完成", "done": self = .done
            default: return nil
            }
        }

        /// 按看法挑出来(不排序)
        func pick(_ book: TodoBook, now: Date, calendar: Calendar) -> [TodoItem] {
            switch self {
            case .today:
                let today = calendar.startOfDay(for: now)
                return book.items.filter { !$0.isDone && ($0.doToday || TodoQuery.dueOnOrBefore($0, today: today, calendar: calendar)) }
            case .all:
                return book.items.filter { !$0.isDone }
            case .done:
                return book.items.filter(\.isDone)
            }
        }
    }

    /// 一个看法下该出现的条目,已排好序
    static func items(_ book: TodoBook, view: View, now: Date, calendar: Calendar) -> [TodoItem] {
        view.pick(book, now: now, calendar: calendar).sorted { dueOrder($0, $1, now: now, calendar: calendar) }
    }

    /// 到期在今天或已过期的(只有日期的当天不算过期,但算「今天到期」)
    static func dueOnOrBefore(_ item: TodoItem, today: Date, calendar: Calendar) -> Bool {
        guard let due = item.due else { return false }
        return calendar.startOfDay(for: due) <= today
    }

    /// 过期的排最前,再按到期早的,没到期按编号
    static func dueOrder(_ a: TodoItem, _ b: TodoItem, now: Date, calendar: Calendar) -> Bool {
        let aOverdue = TodoTools.overdue(a, now: now, calendar: calendar), bOverdue = TodoTools.overdue(b, now: now, calendar: calendar)
        if aOverdue != bOverdue { return aOverdue }
        switch (a.due, b.due) {
        case let (aDue?, bDue?) where aDue != bDue: return aDue < bDue
        case (nil, .some): return false
        case (.some, nil): return true
        default: return a.id < b.id
        }
    }
}
