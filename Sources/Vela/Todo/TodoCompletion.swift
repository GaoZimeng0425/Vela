import Foundation

/// 勾掉与重开(面板、工具、通知上的按钮、交接协调器都走这里):带重复的一条勾掉时接着记下一条
extension TodoBook {
    /// 勾掉。没有这条、或已经勾掉的不动(重复叫不会记出两条下一次)
    mutating func complete(_ id: Int, at time: Date, calendar: Calendar = .current) {
        guard let index = items.firstIndex(where: { $0.id == id }), !items[index].isDone else { return }
        items[index].completedAt = time
        guard let rule = items[index].repeats else { return }
        var next = followUp(of: items[index], rule: rule, id: nextID, at: time, calendar: calendar)
        next.rank = items[index].rank
        items[index].repeats = nil // 规则跟着下一条走:重开再勾不会记出第二条
        items[index].followUpRule = rule
        items[index].followUpID = next.id
        nextID += 1
        items.append(next)
    }

    /// 重开。勾掉时记出来的下一条若还没被动过,一并收回、规则还给这一条(点错圆圈不留两条);改过任何一处就留着
    mutating func reopen(_ id: Int, calendar: Calendar = .current) {
        guard let index = items.firstIndex(where: { $0.id == id }), let completedAt = items[index].completedAt else { return }
        items[index].completedAt = nil
        let item = items[index]
        guard let rule = item.followUpRule, let follow = items.first(where: { $0.id == item.followUpID }) else { return }
        var expected = followUp(of: item, rule: rule, id: follow.id, at: completedAt, calendar: calendar)
        // 记下时刻只做记录;名次会随别的卡挪动重排,都不算动过
        expected.createdAt = follow.createdAt
        expected.rank = follow.rank
        guard follow == expected else { return }
        items[index].repeats = rule
        items[index].followUpRule = nil
        items[index].followUpID = nil
        items.removeAll { $0.id == follow.id }
    }

    /// 带重复的一条在 `time` 勾掉后,下一条该长什么样
    private func followUp(of item: TodoItem, rule: TodoRepeat, id: Int, at time: Date, calendar: Calendar) -> TodoItem {
        let base = rule.anchor ?? item.due ?? calendar.startOfDay(for: time)
        let carried = rule.carried(from: base, calendar: calendar)
        var next = TodoItem(id: id, title: item.title, note: item.note, priority: item.priority,
                            due: carried.next(after: base, completedAt: time, calendar: calendar), dueHasTime: item.dueHasTime,
                            remindBefore: item.remindBefore, createdAt: time, completedAt: nil, doToday: false, columnID: item.columnID)
        next.tags = item.tags
        next.repeats = carried
        return next
    }
}
