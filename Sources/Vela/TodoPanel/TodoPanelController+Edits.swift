import Foundation
import Session
import TaskBoard

/// 面板改账的那一部分(开合与窗口在 `TodoPanelController.swift`)
extension TodoPanelController {
    // MARK: - 面板改账(程序直接改,不过主 Agent、不开一轮;ADR-0056 第 6 条)

    /// 点圆圈:勾掉 / 重开
    func toggleDone(_ id: Int) {
        modify { book in
            guard let index = book.items.firstIndex(where: { $0.id == id }) else { return }
            if book.items[index].isDone { book.reopen(id) } else { book.complete(id, at: Date()) }
        }
    }

    func setPriority(_ id: Int, _ priority: TodoPriority?) {
        modify { book in
            guard let index = book.items.firstIndex(where: { $0.id == id }) else { return }
            book.items[index].priority = priority
        }
    }

    /// 设成重复或停掉
    func setRepeat(_ id: Int, _ unit: TodoRepeat.Unit?) {
        modify { book in
            guard let index = book.items.firstIndex(where: { $0.id == id }) else { return }
            let anchor = book.items[index].repeats?.anchor
            book.items[index].repeats = unit.map { TodoRepeat($0) }
            book.items[index].repeats?.anchor = anchor
        }
    }

    /// 「今天做」开关
    func setDoToday(_ id: Int, _ on: Bool) {
        modify { book in
            guard let index = book.items.firstIndex(where: { $0.id == id }) else { return }
            book.items[index].doToday = on
        }
    }

    /// 改到期(挑日期、明天、清除都走这里;只有日期)
    func setDueDate(_ id: Int, _ due: Date?) {
        modify { book in
            guard let index = book.items.firstIndex(where: { $0.id == id }) else { return }
            book.items[index].due = due
            book.items[index].dueHasTime = false
            book.items[index].repeats?.monthDay = nil
            book.items[index].repeats?.anchor = nil
        }
    }

    /// 「⋯ → 删除」:整条移进 `deleted`(编号不复用),撤销条出这条;挑日期的小面板一并收掉
    func remove(_ id: Int) {
        guard let removed = book.items.first(where: { $0.id == id }) else { return }
        lastRemoved = removed
        closeDatePicker()
        modify { $0.remove(id, at: Date()) }
    }

    /// 撤销条上的「撤销」:原条整条放回(编号不变、交接字段原样),放回后补一次收尾(第 7、11 条)
    func undoRemove() {
        guard let removed = lastRemoved else { return }
        let id = removed.id
        modify { _ = $0.restore(id) }
        lastRemoved = nil
        settleAfterRestore(id)
    }

    /// 「⋯ → 交给 Vela」:把那句固定话发进对话(第 8 条;开不开这轮由主 Agent 接了话再说)
    func handOff(_ id: Int) {
        guard let item = book.items.first(where: { $0.id == id }) else { return }
        handoffSend(TodoHandoffSentence.render(number: item.id, title: item.title))
    }

    /// 开着交接(有交接、结局为空、看板上那件没结束):「⋯」里那一项变灰(第 12 条)
    func isHandingOff(_ item: TodoItem) -> Bool {
        guard let handoff = item.handoff, handoff.isOpen else { return false }
        return board.card(taskID: handoff.taskID).map { !$0.column.isFinished } ?? true
    }

    /// 行上的交接状态那一小字(第 9 条):「已交给 Vela · t-xxxx(进行中)」;没办成写「没办成」。
    /// 已完成的条目不出(那行在「已完成」看法里,勾的状态自己说了)
    func handoffStatus(of item: TodoItem) -> String? {
        guard let handoff = item.handoff, !item.isDone else { return nil }
        let phase: String
        if let outcome = handoff.outcome, outcome.isUnfinished {
            phase = "没办成"
        } else if let column = board.card(taskID: handoff.taskID)?.column {
            phase = Self.phaseName(column)
        } else {
            phase = "进行中"
        }
        return "已交给 Vela · \(handoff.taskID)(\(phase))"
    }

    /// 看板的列在行上的人话(与任务卡的列名同一套)
    private static func phaseName(_ column: TaskColumn) -> String {
        switch column {
        case .dispatched: "已派"
        case .running: "进行中"
        case .awaitingApproval: "等放行"
        case .completed, .failed, .stopped: "进行中" // 结局没记上时按还在办写(协调器结清后 outcome 会接上)
        }
    }

    /// 改账;写不了盘返回 false(账没动)
    @discardableResult
    func modify(_ change: @escaping @Sendable (inout TodoBook) -> Void) -> Bool {
        defer { refresh() } // 写盘广播(组装根接的)也会叫一次;这里直接刷,不接广播的场合(测试)也看得到
        do {
            _ = try store.modify(change)
            return true
        } catch {
            DebugLog.write("待办面板没改成账:\(error)") // 写不了盘:重读回旧账
            return false
        }
    }
}
