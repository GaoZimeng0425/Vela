import Foundation

/// 看板(ADR-0065):列、拖到哪一列第几个、列内排序
extension TodoPanelController {
    /// 标签过滤下这一条出不出现
    func shows(_ item: TodoItem) -> Bool {
        tagFilter.map { item.tags?.contains($0) == true } ?? true
    }

    /// 看板上的几列:用户定的列在前,每列里是没做完的条(按这一列的排序);最后那列虚拟的「已完成」
    var boardColumns: [TodoBoardColumn] {
        let now = Date()
        let done = book.items.filter { $0.isDone && shows($0) }
            .sorted { ($0.completedAt ?? .distantPast) > ($1.completedAt ?? .distantPast) }
        let doneColumn = TodoBoardColumn(kind: .done, items: Array(done.prefix(TodoBoardColumn.doneLimit)),
                                         omitted: max(0, done.count - TodoBoardColumn.doneLimit))
        return book.columns.map { column in
            TodoBoardColumn(kind: .user(column), items: book.openItems(in: column, now: now, calendar: .current).filter(shows))
        } + [doneColumn]
    }

    /// 看板上把一条挪到哪一列:拖进「已完成」= 勾掉;从「已完成」拖回一列 = 重开并换列。
    /// 已经在那儿了(拖回原列、做完的再拖进「已完成」)不动账,不白写一次盘
    func move(_ id: Int, to column: TodoBoardColumn) {
        guard let item = book.items.first(where: { $0.id == id }) else { return }
        if column.isDone {
            guard !item.isDone else { return }
        } else {
            guard item.isDone || book.column(of: item)?.id != column.column?.id else { return }
        }
        modify { book in
            guard let index = book.items.firstIndex(where: { $0.id == id }) else { return }
            if column.isDone {
                book.complete(id, at: Date())
            } else {
                book.reopen(id)
                book.items[index].columnID = column.column?.id
            }
        }
    }

    /// 松手落在某列 `before` 那张卡前面(nil = 末尾)。同一列里挪了位置,这一列改成手动排序;
    /// 拖进手动排序的别的列,落在松手的地方;拖进按规则排的别的列,只换列
    func drop(_ id: Int, to column: TodoBoardColumn, before: Int?) {
        guard let target = column.column, let item = book.items.first(where: { $0.id == id }) else { return move(id, to: column) }
        let order = column.items.map(\.id)
        if let position = order.firstIndex(of: id) {
            let successor = order.indices.contains(position + 1) ? order[position + 1] : nil
            guard before != successor, before != id else { return } // 原地放下
        } else if target.sort != .manual {
            return move(id, to: column)
        }
        modify { $0.place(item.id, column: target.id, before: before, now: Date(), calendar: .current) }
    }

    /// 「⋯ → 上移 / 下移 / 移到最前」:`offset` 负数往前;到头了不动
    func nudge(_ id: Int, by offset: Int) {
        guard let column = boardColumns.first(where: { $0.items.contains { $0.id == id } && !$0.isDone }) else { return }
        let order = column.items.map(\.id)
        guard let position = order.firstIndex(of: id) else { return }
        let wanted = min(max(position + offset, 0), order.count - 1)
        guard wanted != position else { return }
        var rest = order
        rest.remove(at: position)
        drop(id, to: column, before: wanted < rest.count ? rest[wanted] : nil)
    }

    func setSort(_ sort: TodoSort, column: TodoColumn) {
        modify { $0.setSort(sort, column: column.id, now: Date(), calendar: .current) }
    }

    /// 列头「⋯ → 删除这一列…」:里面的待办挪到第一列(只剩一列时账不动)
    func removeColumn(_ column: TodoColumn) {
        modify { $0.removeColumn(id: column.id) }
    }
}
