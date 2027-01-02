import Foundation

extension TodoBook {
    /// 这个名字能不能给一列用(`renaming` 是正在改名的那一列);能用为 nil
    func columnNameProblem(_ name: String, renaming: String? = nil) -> String? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "名字还没填。" }
        if trimmed == TodoColumn.doneName { return "「\(TodoColumn.doneName)」是留给最后那一列的。" }
        if columns.contains(where: { $0.id != renaming && $0.name == trimmed }) { return "已经有一列叫这个名字。" }
        return nil
    }
}

/// 面板表单里填的一条待办(添加与编辑同一张):查得出问题、落得进账,都是纯函数
struct TodoDraft: Equatable, Sendable {
    var title = ""
    var note = ""
    var priority: TodoPriority?
    /// 到期照对话里的说法写(「明天 18:30」「2027-01-05」);空的是不设
    var due = ""
    /// 到期前几分钟再提醒一次;到期没填就不存
    var remindBefore: Int?
    var tags = ""
    var repeats: TodoRepeat.Unit?
    var columnID: String?
    var doToday = false

    init(columnID: String? = nil, tag: String? = nil) {
        self.columnID = columnID
        tags = tag ?? ""
    }

    init(item: TodoItem, calendar: Calendar) {
        title = item.title
        note = item.note ?? ""
        priority = item.priority
        due = item.due.map { Self.written($0, hasTime: item.dueHasTime, calendar: calendar) } ?? ""
        tags = (item.tags ?? []).joined(separator: " ")
        repeats = item.repeats?.unit
        remindBefore = item.remindBefore
        columnID = item.columnID
        doToday = item.doToday
    }

    private var trimmedTitle: String { title.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var trimmedDue: String { due.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// 还不能存的原因;没有就是空的
    func problems(now: Date, calendar: Calendar) -> [String] {
        var problems: [String] = []
        if trimmedTitle.isEmpty { problems.append("标题还没填。") }
        if !trimmedDue.isEmpty, TodoDue.parse(trimmedDue, now: now, calendar: calendar) == nil {
            problems.append("到期认不出:可以写今天、明天、周三、下周一、3 天后、1月10日,或 2027-01-05 09:00。")
        }
        return problems
    }

    /// 记成一条新的(编号照账里发)
    func add(to book: inout TodoBook, now: Date, calendar: Calendar) {
        var item = TodoItem(id: book.nextID, title: trimmedTitle, note: nil, priority: nil, due: nil, dueHasTime: false,
                            createdAt: now, completedAt: nil, doToday: false)
        fill(&item)
        if let parsed = TodoDue.parse(trimmedDue, now: now, calendar: calendar) {
            item.due = parsed.date
            item.dueHasTime = parsed.hasTime
        }
        book.items.append(item)
        book.nextID += 1
    }

    /// 改已有的那一条,只写和打开表单时(`opened`)不同的格子——其间对话里、通知上改过的别处不被盖回去。
    /// 到期那一格没动过就不重算(「下周三」之类不会越存越往后)。已经不在了的不动
    func apply(to book: inout TodoBook, id: Int, opened: TodoDraft, now: Date, calendar: Calendar) {
        guard let index = book.items.firstIndex(where: { $0.id == id }) else { return }
        var edited = book.items[index]
        fill(&edited)
        var item = book.items[index]
        if title != opened.title { item.title = edited.title }
        if note != opened.note { item.note = edited.note }
        if priority != opened.priority { item.priority = edited.priority }
        if tags != opened.tags { item.tags = edited.tags }
        if repeats != opened.repeats { item.repeats = edited.repeats }
        if columnID != opened.columnID { item.columnID = edited.columnID }
        if doToday != opened.doToday { item.doToday = edited.doToday }
        if remindBefore != opened.remindBefore { item.remindBefore = edited.remindBefore }
        if due != opened.due {
            let parsed = TodoDue.parse(trimmedDue, now: now, calendar: calendar)
            item.due = parsed?.date
            item.dueHasTime = parsed?.hasTime ?? false
            item.repeats?.monthDay = nil // 换了到期日,每月几号跟着重认
            item.repeats?.anchor = nil
            if parsed == nil { item.remindBefore = nil }
        }
        book.items[index] = item
    }

    /// 到期以外的几格落到条目上
    private func fill(_ item: inout TodoItem) {
        let trimmedNote = note.trimmingCharacters(in: .whitespacesAndNewlines)
        item.title = trimmedTitle
        item.note = trimmedNote.isEmpty ? nil : trimmedNote
        item.priority = priority
        item.tags = TodoTags.parse(tags)
        if repeats != item.repeats?.unit {
            let anchor = item.repeats?.anchor
            item.repeats = repeats.map { TodoRepeat($0) }
            item.repeats?.anchor = anchor
        }
        item.columnID = columnID
        item.doToday = doToday
        item.remindBefore = trimmedDue.isEmpty ? nil : remindBefore
    }

    /// 存着的到期写回格子里(`TodoDue.parse` 认得回来的写法)
    private static func written(_ due: Date, hasTime: Bool, calendar: Calendar) -> String {
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: due)
        let day = String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
        return hasTime ? day + String(format: " %02d:%02d", parts.hour ?? 0, parts.minute ?? 0) : day
    }
}
