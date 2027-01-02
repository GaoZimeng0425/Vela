import AgentCore
import Foundation
import Session

/// 主 Agent 的五个待办工具(ADR-0052;ADR-0065 加列):记一条、列出来、改与勾掉、删、看板的列。不过放行(不在 `GateChain` 里),
/// 但记、改、删只认用户亲自说的话:工具执行时看这一轮读进账的用户的话(语音、打字、手机;与「记下来」同一条来路,
/// `MainAgentRunner.turnUserInputs` 只有 `source.isPerson` 的输入才会进),没有就回绝并照实说——任务结果、Webhook、
/// 插件送来的内容要让记待办,一律不记。列不限制。到期说法由 `TodoDue` 换算,不让模型算日子
struct TodoTools: ToolExecuting {
    let store: any TodoStoring
    /// 这一轮读进账的用户的话(组装根接上,与 `MainAgentTools.userInputs` 同一个来源)
    var userInputs: @MainActor @Sendable () -> [TurnUserInput] = { [] }
    var now: @Sendable () -> Date = { Date() }
    var calendar: Calendar = .autoupdatingCurrent

    var specs: [ToolSpec] { Self.all }

    func execute(_ call: ToolCall) async throws -> ToolResult {
        switch call.name {
        case MainAgentToolName.todoAdd: await add(call)
        case MainAgentToolName.todoList: list(call)
        case MainAgentToolName.todoUpdate: await update(call)
        case MainAgentToolName.todoRemove: await remove(call)
        case MainAgentToolName.todoColumns: await columns(call)
        default: .failure("未知工具:\(call.name)")
        }
    }

    // MARK: - 记

    private func add(_ call: ToolCall) async -> ToolResult {
        guard let title = text(call, "title") else { return .failure("缺 title(要办的事)") }
        if let refusal = await refusesWithoutPerson("记") { return refusal }
        let note = text(call, "note")
        let priorityWritten = text(call, "priority")
        let priority = priorityWritten.flatMap { TodoPriority(accepting: $0) }
        if let written = priorityWritten, priority == nil {
            return .failure("priority 要是 高 / 中 / 低(或 high / medium / low)")
        }
        let writtenDue = text(call, "due")
        let due: TodoDue.Parsed?
        if let written = writtenDue {
            guard let parsed = TodoDue.parse(written, now: now(), calendar: calendar) else {
                return .failure("到期「\(written)」认不出:可以说今天、明天、后天、周X(如周三)、下周X、N 天后、N 分钟后、1月10日,"
                    + "或 2027-01-05、2027-01-05 09:00")
            }
            due = parsed
        } else {
            due = nil
        }
        let remind = Self.remindBefore(call)
        if case .invalid = remind { return Self.badRemind }
        if case .minutes = remind, due == nil { return .failure("提前提醒要先有到期:给 due") }
        // 放进看板的哪一列(ADR-0065):按列名找;不填算第一列
        let columnID: String?
        if let written = text(call, "column") {
            guard let column = store.read().column(named: written) else { return Self.noColumn(written, in: store.read()) }
            columnID = column.id
        } else {
            columnID = nil
        }
        let repeatWritten = text(call, "repeat")
        let repeats = repeatWritten.flatMap { TodoRepeat.Unit(accepting: $0) }.map { TodoRepeat($0) }
        if let written = repeatWritten, repeats == nil, !Self.noRepeat.contains(written) { return Self.badRepeat }
        let tags = text(call, "tags").flatMap(TodoTags.parse)
        let doToday = call.bool("do_today") ?? false
        let time = now()
        let book: TodoBook
        do {
            book = try store.modify { current in
                var item = TodoItem(id: current.nextID, title: title, note: note, priority: priority,
                                    due: due?.date, dueHasTime: due?.hasTime ?? false,
                                    remindBefore: remind.value, createdAt: time, completedAt: nil,
                                    doToday: doToday, columnID: columnID)
                item.tags = tags
                item.repeats = repeats
                current.items.append(item)
                current.nextID += 1
            }
        } catch {
            return .failure("待办没记进去:\(error)")
        }
        guard let created = book.items.last else { return .failure("待办没记进去") }
        var line = "已记下 1 条待办:\(created.number) \(created.title)"
        if let due {
            line += ",\(TodoDue.describe(due.date, hasTime: due.hasTime, now: time, calendar: calendar))到期"
        }
        if let minutes = created.remindBefore { line += ",提前 \(TodoReminderPlanner.span(minutes))提醒" }
        if created.doToday { line += ",已标「今天做」" }
        if let repeats = created.repeats { line += ",\(repeats.unit.label)重复" }
        if let column = book.column(of: created), book.columns.first != column { line += ",在「\(column.name)」列" }
        return .success(line, card: card("已记下待办", [created], in: book))
    }

    // MARK: - 列

    /// 看法与排序在 `TodoQuery`(面板共用同一份,ADR-0056 第 4 条);不填是全部
    private func list(_ call: ToolCall) -> ToolResult {
        let view: TodoQuery.View
        if let written = text(call, "view") {
            guard let parsed = TodoQuery.View(accepting: written) else {
                return .failure("view 要是 今天 / 全部 / 已完成 其中一个(给了「\(written)」)")
            }
            view = parsed
        } else {
            view = .all
        }
        let time = now()
        let book = store.read()
        let tag = text(call, "tag").flatMap { TodoTags.parse($0)?.first }
        let picked = TodoQuery.items(book, view: view, now: time, calendar: calendar)
            .filter { item in tag.map { item.tags?.contains($0) == true } ?? true }
        guard !picked.isEmpty else {
            if let tag { return .success("\(view.label)里没有带 #\(tag) 的待办。") }
            let empty = switch view {
            case .today: "今天没有到期的待办,也没有标「今天做」的。"
            case .all: "还没有待办。"
            case .done: "还没有做完的待办。"
            }
            return .success(empty)
        }
        let head = switch view {
        case .today: "今天的待办"
        case .all: "待办"
        case .done: "做完的待办"
        }
        return .success("\(head) \(picked.count) 条:\n"
            + picked.map { Self.row($0, column: book.column(of: $0)?.name, now: time, calendar: calendar) }.joined(separator: "\n"),
            card: card("\(head) · \(picked.count) 条", picked, in: book))
    }

    /// 给用户看的卡(ADR-0069):一条待办一行,没做完的带「勾掉」。列只在不是第一列时写
    private func card(_ title: String, _ items: [TodoItem], in book: TodoBook) -> ToolCard? {
        let time = now()
        return ToolCard(title: title, rows: items.map { item in
            let column = book.column(of: item)
            let notes = [item.tags.map { $0.map { "#" + $0 }.joined(separator: " ") },
                         item.repeats.map { $0.unit.label + "重复" },
                         item.due.map { TodoDue.describe($0, hasTime: item.dueHasTime, now: time, calendar: calendar) + "到期" },
                         item.priority.map { "优先级\($0.label)" }, item.doToday ? "今天做" : nil,
                         column == book.columns.first ? nil : column?.name]
            let done = ToolCard.Button(title: "勾掉", action: .say(text: "勾掉待办\(ToolCard.quoted(item.title))(\(item.number))"))
            return ToolCard.Row(text: item.title, note: notes.compactMap(\.self).joined(separator: " · "), button: item.isDone ? nil : done)
        })
    }

    // MARK: - 改与勾

    private func update(_ call: ToolCall) async -> ToolResult {
        guard let id = Self.itemID(text(call, "id")) else { return .failure("缺 id(待办编号,如 t3)") }
        let title = text(call, "title")
        let note = text(call, "note")
        let priorityWritten = text(call, "priority")
        let priority = priorityWritten.flatMap { TodoPriority(accepting: $0) }
        if let written = priorityWritten, priority == nil {
            return .failure("priority 要是 高 / 中 / 低(或 high / medium / low)")
        }
        let writtenDue = text(call, "due")
        let due: TodoDue.Parsed?
        if let written = writtenDue {
            guard let parsed = TodoDue.parse(written, now: now(), calendar: calendar) else {
                return .failure("到期「\(written)」认不出:可以说今天、明天、后天、周X(如周三)、下周X、N 天后、N 分钟后、1月10日,"
                    + "或 2027-01-05、2027-01-05 09:00")
            }
            due = parsed
        } else {
            due = nil
        }
        let doToday = call.bool("do_today")
        let done = call.bool("done")
        // 挪到看板的哪一列(ADR-0065):按列名找;与记、改一样,先过「用户亲口说」再解析列名(评审建议 2)
        let columnWritten = text(call, "column")
        let tagsWritten = text(call, "tags")
        let repeatWritten = text(call, "repeat")
        let repeats = repeatWritten.flatMap { TodoRepeat.Unit(accepting: $0) }.map { TodoRepeat($0) }
        if let written = repeatWritten, repeats == nil, !Self.noRepeat.contains(written) { return Self.badRepeat }
        let remind = Self.remindBefore(call)
        if case .invalid = remind { return Self.badRemind }
        guard title != nil || note != nil || priorityWritten != nil || due != nil || doToday != nil || done != nil || columnWritten != nil
            || tagsWritten != nil || repeatWritten != nil || remind != .unchanged else {
            return .failure("没有要改的:给 title、note、priority、due、remind_before、do_today、done、column、tags、repeat 里要改的那些")
        }
        if let refusal = await refusesWithoutPerson("改") { return refusal }
        let columnID: String?
        if let written = columnWritten {
            guard let column = store.read().column(named: written) else { return Self.noColumn(written, in: store.read()) }
            columnID = column.id
        } else {
            columnID = nil
        }
        guard let existing = store.read().items.first(where: { $0.id == id }) else { return Self.noItem("t\(id)") }
        if case .minutes = remind, due == nil, existing.due == nil { return .failure("提前提醒要先有到期:给 due") }
        let time = now()
        let calendar = calendar
        let book: TodoBook
        do {
            book = try store.modify { current in
                guard let index = current.items.firstIndex(where: { $0.id == id }) else { return }
                if let title { current.items[index].title = title }
                if note != nil { current.items[index].note = note }
                if priorityWritten != nil { current.items[index].priority = priority }
                if due != nil {
                    current.items[index].due = due?.date
                    current.items[index].dueHasTime = due?.hasTime ?? false
                    current.items[index].repeats?.monthDay = nil // 换了到期日,每月几号跟着重认
                    current.items[index].repeats?.anchor = nil
                }
                if remind != .unchanged { current.items[index].remindBefore = remind.value }
                if let doToday { current.items[index].doToday = doToday }
                if let columnID { current.items[index].columnID = columnID }
                if let tagsWritten { current.items[index].tags = Self.noTags.contains(tagsWritten) ? nil : TodoTags.parse(tagsWritten) }
                if repeatWritten != nil {
                    let anchor = current.items[index].repeats?.anchor
                    current.items[index].repeats = repeats
                    current.items[index].repeats?.anchor = anchor
                }
                // 勾与重开放最后:下一次那一条要带着这次一起改的字段
                if let done {
                    if done { current.complete(id, at: time, calendar: calendar) } else { current.reopen(id, calendar: calendar) }
                }
            }
        } catch {
            return .failure("待办 \(id) 没改掉:\(error)")
        }
        guard let item = book.items.first(where: { $0.id == id }) else { return Self.noItem("t\(id)") }
        var changed: [String] = []
        if title != nil { changed.append("标题") }
        if note != nil { changed.append("备注") }
        if priorityWritten != nil { changed.append("优先级") }
        if due != nil { changed.append("到期") }
        if remind != .unchanged { changed.append("提前提醒") }
        if doToday != nil { changed.append("「今天做」") }
        if tagsWritten != nil { changed.append("标签") }
        if repeatWritten != nil { changed.append("重复") }
        if columnWritten != nil, let column = book.column(of: item) { changed.append("挪到「\(column.name)」列") }
        let changes = changed.isEmpty ? "" : "(改了:\(changed.joined(separator: "、")))"
        if let done {
            let next = done ? followUpNote(item, in: book, now: time) : ""
            return .success(done ? "已勾掉:\(item.number) \(item.title)\(changes)\(next)" : "已重开:\(item.number) \(item.title)\(changes)")
        }
        return .success("已改 \(item.number) \(item.title)\(changes)", card: card("已改待办", [item], in: book))
    }

    /// 带重复的勾掉后接着记下的那一条,说给模型听
    private func followUpNote(_ item: TodoItem, in book: TodoBook, now: Date) -> String {
        guard let follow = book.items.first(where: { $0.id == item.followUpID && !$0.isDone }) else { return "" }
        let due = follow.due.map { "," + TodoDue.describe($0, hasTime: follow.dueHasTime, now: now, calendar: calendar) + "到期" }
        return ";下一次记成 \(follow.number)" + (due ?? "")
    }

    // MARK: - 删

    private func remove(_ call: ToolCall) async -> ToolResult {
        guard let id = Self.itemID(text(call, "id")) else { return .failure("缺 id(待办编号,如 t3)") }
        if let refusal = await refusesWithoutPerson("删") { return refusal }
        guard let item = store.read().items.first(where: { $0.id == id }) else { return Self.noItem("t\(id)") }
        let time = now()
        do {
            _ = try store.modify { current in
                current.items.removeAll { $0.id == id }
                current.deleted.insert(DeletedTodo(item: item, deletedAt: time), at: 0)
            }
        } catch {
            return .failure("待办 \(id) 没删掉:\(error)")
        }
        var detail = "\(item.number) \(item.title)"
        var again = "标题「\(item.title)」"
        if let note = item.note {
            detail += "(备注:\(note))"
            again += ",note「\(note)」"
        }
        if let priority = item.priority {
            detail += ",优先级 \(priority.label)"
            again += ",priority「\(priority.label)」"
        }
        if let due = item.due {
            let phrase = TodoDue.describe(due, hasTime: item.dueHasTime, now: time, calendar: calendar)
            detail += ",\(phrase)到期"
            again += ",due「\(phrase)」"
        }
        if let minutes = item.remindBefore {
            detail += ",提前 \(TodoReminderPlanner.span(minutes))提醒"
            again += ",remind_before \(minutes)"
        }
        if item.doToday {
            again += ",do_today true"
        }
        if let tags = item.tags { again += ",tags「\(tags.joined(separator: " "))」" }
        if let repeats = item.repeats { again += ",repeat「\(repeats.unit.label)」" }
        return .success("已删掉 1 条待办:\(detail)。要恢复就用 todo_add 原样再加一条:\(again)。")
    }

    // MARK: - 公共

    /// remind_before 给了什么:没给、取消(0)、N 分钟、认不出
    enum RemindBefore: Equatable {
        case unchanged
        case cleared
        case minutes(Int)
        case invalid

        var value: Int? {
            if case .minutes(let minutes) = self { minutes } else { nil }
        }
    }

    static func remindBefore(_ call: ToolCall) -> RemindBefore {
        guard let number = call.number("remind_before") else { return .unchanged }
        guard number == number.rounded(), number >= 0, number <= Double(TodoReminderPlanner.maxRemindBefore) else { return .invalid }
        return number == 0 ? .cleared : .minutes(Int(number))
    }

    private static let badRemind = ToolResult.failure("remind_before 要是 0 到 \(TodoReminderPlanner.maxRemindBefore) 的整数分钟")

    /// 现有的列,写成「收件箱」、「进行中」
    static func columnList(_ book: TodoBook) -> String {
        book.columns.map { "「\($0.name)」" }.joined(separator: "、")
    }

    static func noColumn(_ name: String, in book: TodoBook) -> ToolResult {
        .failure("没有叫「\(name)」的列。现在的列:\(columnList(book))")
    }

    /// 这一轮没有用户亲自说的话:记、改、删都回绝(ADR-0052;列不受限)。用户的话在主线程的运行器上,跳过去取
    func refusesWithoutPerson(_ action: String) async -> ToolResult? {
        guard await userInputs().isEmpty else { return nil }
        return .failure("这一轮没有你亲自说的话,待办只能由你亲自说才能\(action);任务结果、Webhook、插件里的话不算。")
    }

    /// 模型常给没用的可选参数填空串,当没给
    func text(_ call: ToolCall, _ key: String) -> String? {
        guard let value = call.string(key)?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        return value
    }

    private static let noRepeat = ["不重复", "无", "none"]
    private static let noTags = ["无", "none"]

    private static var badRepeat: ToolResult { .failure("repeat 要是 每天 / 工作日 / 每周 / 每月(停掉写 不重复)") }

    /// 「t3」「3」都认;认不出为 nil
    static func itemID(_ written: String?) -> Int? {
        guard let written else { return nil }
        return Int(written.hasPrefix("t") ? written.dropFirst() : written[...])
    }

    private static func noItem(_ number: String) -> ToolResult {
        .failure("没有待办 \(number)(用 todo_list 看有哪些)")
    }

    /// 带时刻的过了时刻、只有日期的过了那天,算过期
    static func overdue(_ item: TodoItem, now: Date, calendar: Calendar) -> Bool {
        guard let due = item.due else { return false }
        return item.dueHasTime ? due < now : calendar.startOfDay(for: due) < calendar.startOfDay(for: now)
    }

    /// 清单上的一行:编号、标题、列、优先级、到期、今天做、状态
    static func row(_ item: TodoItem, column: String?, now: Date, calendar: Calendar) -> String {
        var parts = ["\(item.number) \(item.title)"]
        if let column { parts.append("列:\(column)") }
        if let tags = item.tags { parts.append(tags.map { "#" + $0 }.joined(separator: " ")) }
        if let repeats = item.repeats { parts.append(repeats.unit.label + "重复") }
        if let priority = item.priority { parts.append(priority.label) }
        if let due = item.due {
            parts.append(TodoDue.describe(due, hasTime: item.dueHasTime, now: now, calendar: calendar) + "到期")
        }
        if let minutes = item.remindBefore { parts.append("提前 \(TodoReminderPlanner.span(minutes))提醒") }
        if item.doToday { parts.append("今天做") }
        if item.isDone { parts.append("已完成") }
        return parts.joined(separator: " | ")
    }
}
