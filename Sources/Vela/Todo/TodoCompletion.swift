import Foundation

/// 勾掉与重开(面板、工具、通知上的按钮、交接协调器都走这里):带重复的一条勾掉时接着记下一条
extension TodoBook {
    /// 勾掉。没有这条、或已经勾掉的不动(重复叫不会记出两条下一次)
    mutating func complete(_ id: Int, at time: Date, calendar: Calendar = .current) {
        guard let index = items.firstIndex(where: { $0.id == id }), !items[index].isDone else { return }
        items[index].completedAt = time
        guard let rule = items[index].repeats else { return }
        let done = items[index]
        let base = done.due ?? calendar.startOfDay(for: time)
        let anchored = rule.anchored(to: base, calendar: calendar)
        var next = TodoItem(id: nextID, title: done.title, note: done.note, priority: done.priority,
                            due: anchored.next(after: base, completedAt: time, calendar: calendar), dueHasTime: done.dueHasTime,
                            remindBefore: done.remindBefore, createdAt: time, completedAt: nil, doToday: false, columnID: done.columnID)
        next.tags = done.tags
        next.repeats = anchored
        next.rank = done.rank
        items[index].repeats = nil // 规则跟着下一条走:重开再勾不会记出第二条
        items[index].followUpID = next.id
        nextID += 1
        items.append(next)
    }

    /// 重开。勾掉时记出来的下一条若还没被动过,一并收回、规则还给这一条(点错圆圈不留两条)
    mutating func reopen(_ id: Int) {
        guard let index = items.firstIndex(where: { $0.id == id }), items[index].isDone else { return }
        items[index].completedAt = nil
        let item = items[index]
        guard let follow = items.first(where: { $0.id == item.followUpID }), !follow.isDone, follow.handoff == nil,
              follow.title == item.title, follow.note == item.note, follow.priority == item.priority, follow.tags == item.tags,
              follow.remindBefore == item.remindBefore
        else { return }
        items[index].repeats = follow.repeats
        items[index].followUpID = nil
        items.removeAll { $0.id == follow.id }
    }
}
