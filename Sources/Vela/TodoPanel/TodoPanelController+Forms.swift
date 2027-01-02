import Foundation

/// 面板开着的表单
enum TodoSheet: Identifiable {
    /// 添加(`id` 是 nil)或编辑一条
    case item(id: Int?, draft: TodoDraft)
    /// 添加(nil)或改名一列
    case column(TodoColumn?)

    var id: String {
        switch self {
        case .item(let id, _): "item-\(id ?? 0)"
        case .column(let column): "column-\(column?.id ?? "")"
        }
    }
}

/// 面板里直接打字(添加、编辑、列名)与导入导出
extension TodoPanelController {
    /// 「添加待办…」:看板上从哪一列点的就先填哪一列;正按标签过滤时先填上那个标签
    func requestAdd(columnID: String? = nil) {
        sheet = .item(id: nil, draft: TodoDraft(columnID: columnID, tag: tagFilter))
    }

    func requestEdit(_ id: Int) {
        guard let item = book.items.first(where: { $0.id == id }) else { return }
        closeDatePicker()
        sheet = .item(id: id, draft: TodoDraft(item: item, calendar: .current))
    }

    func requestAddColumn() { sheet = .column(nil) }

    func requestRenameColumn(_ column: TodoColumn) { sheet = .column(column) }

    /// 表单按了确认键;有问题的表单点不了确认,这里再挡一次。`opened` 是打开时填的内容。
    /// 没存成返回原因,表单留着;存成了收起表单、返回 nil
    @discardableResult
    func save(_ draft: TodoDraft, id: Int?, opened: TodoDraft) -> String? {
        if let problem = draft.problems(now: Date(), calendar: .current).first { return problem }
        if let id, !store.read().items.contains(where: { $0.id == id }) {
            refresh()
            return "这条在你编辑时已经删掉了,没有保存。"
        }
        let saved = modify { book in
            if let id {
                draft.apply(to: &book, id: id, opened: opened, now: Date(), calendar: .current)
            } else {
                draft.add(to: &book, now: Date(), calendar: .current)
            }
        }
        guard saved else { return "没有保存:待办文件写不进去。" }
        sheet = nil
        return nil
    }

    func saveColumn(_ name: String, renaming column: TodoColumn?) {
        guard book.columnNameProblem(name, renaming: column?.id) == nil else { return }
        modify { book in
            if let column { book.renameColumn(id: column.id, to: name) } else { book.addColumn(named: name) }
        }
        sheet = nil
    }

    // MARK: - 导出与导入

    func exportTodos() {
        guard let url = pickExportURL() else { return }
        do {
            try RegularFile.write(try TodoExchange.export(store.read()), to: url, mode: 0o600)
            notice = "已导出 \(store.read().items.count) 条到 \(url.lastPathComponent)"
        } catch {
            notice = "没有导出:\(error.localizedDescription)"
        }
    }

    func importTodos() {
        guard let url = pickImportURL() else { return }
        do {
            let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            guard size <= TodoExchange.maxBytes else { throw TodoExchange.Failure.tooLarge }
            let incoming = try TodoExchange.parse(try Data(contentsOf: url))
            let before = store.read().items.count
            _ = try store.modify { TodoExchange.merge(incoming, into: &$0) }
            refresh()
            let added = book.items.count - before
            notice = added > 0 ? "导入了 \(added) 条" : "没有新的:文件里的都已经在了"
        } catch let failure as TodoExchange.Failure {
            notice = failure.message
        } catch {
            notice = "没有导入:\(error.localizedDescription)"
        }
    }
}
