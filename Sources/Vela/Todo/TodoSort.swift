import Foundation

/// 看板一列按什么排(ADR-0065「列内排序」);账里只记在列上
enum TodoSort: String, Codable, Sendable, CaseIterable {
    case due
    case manual
    case priority
    case created

    var label: String {
        switch self {
        case .due: "到期"
        case .manual: "手动"
        case .priority: "优先级"
        case .created: "记下时间"
        }
    }

    func sorted(_ items: [TodoItem], now: Date, calendar: Calendar) -> [TodoItem] {
        let byDue: (TodoItem, TodoItem) -> Bool = { TodoQuery.dueOrder($0, $1, now: now, calendar: calendar) }
        switch self {
        case .due:
            return items.sorted(by: byDue)
        case .manual: // 还没排过名次的(新记的、刚拖进来的)在末尾
            return items.sorted { ($0.rank ?? Int.max, $0.id) < ($1.rank ?? Int.max, $1.id) }
        case .priority: // 高、中、低、没填;同一档按到期
            return items.sorted { a, b in
                let left = Self.weight(a.priority), right = Self.weight(b.priority)
                return left == right ? byDue(a, b) : left < right
            }
        case .created: // 新记的在前
            return items.sorted { ($0.createdAt, $0.id) > ($1.createdAt, $1.id) }
        }
    }

    private static func weight(_ priority: TodoPriority?) -> Int {
        priority.flatMap(TodoPriority.allCases.firstIndex(of:)) ?? TodoPriority.allCases.count
    }
}

extension TodoBook {
    /// 一列里没做完的,按这一列的排序规则
    func openItems(in column: TodoColumn, now: Date, calendar: Calendar) -> [TodoItem] {
        let inside = items.filter { !$0.isDone && self.column(of: $0)?.id == column.id }
        return (column.sort ?? .due).sorted(inside, now: now, calendar: calendar)
    }

    mutating func setSort(_ sort: TodoSort, column id: String, now: Date, calendar: Calendar) {
        guard let index = columns.firstIndex(where: { $0.id == id }) else { return }
        // 换成手动时按眼下看到的次序记名次,不让卡片当场跳位
        if sort == .manual, columns[index].sort != .manual {
            rank(openItems(in: columns[index], now: now, calendar: calendar).map(\.id))
        }
        columns[index].sort = sort == .due ? nil : sort
    }

    /// 只记规则、不动名次(导入时带过来的列)
    mutating func setSortDirectly(_ sort: TodoSort?, column id: String) {
        guard let index = columns.firstIndex(where: { $0.id == id }) else { return }
        columns[index].sort = sort
    }

    /// 把一条摆到某列里 `before` 那张的前面(nil = 末尾);这一列随之变成手动排序。做完的拖进来即重开
    mutating func place(_ id: Int, column columnID: String, before: Int?, now: Date, calendar: Calendar) {
        guard let column = columns.first(where: { $0.id == columnID }), items.contains(where: { $0.id == id }) else { return }
        reopen(id)
        var order = openItems(in: column, now: now, calendar: calendar).map(\.id).filter { $0 != id }
        order.insert(id, at: before.flatMap { order.firstIndex(of: $0) } ?? order.count)
        guard let index = items.firstIndex(where: { $0.id == id }),
              let columnIndex = columns.firstIndex(where: { $0.id == columnID }) else { return }
        items[index].columnID = columnID
        rank(order)
        columns[columnIndex].sort = .manual
    }

    private mutating func rank(_ order: [Int]) {
        for (position, id) in order.enumerated() {
            if let index = items.firstIndex(where: { $0.id == id }) { items[index].rank = position }
        }
    }
}
