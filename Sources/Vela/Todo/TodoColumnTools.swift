import AgentCore
import Foundation

extension TodoTools {
    // MARK: - 看板的列(ADR-0065)

    /// 加一列、改列名、删一列:按列名找列。与记、改、删一样只认用户亲自说的话;面板上直接添加、改名走的是同一套账上的函数
    func columns(_ call: ToolCall) async -> ToolResult {
        guard let action = text(call, "action")?.lowercased() else { return .failure("缺 action(add / rename / remove)") }
        if let refusal = await refusesWithoutPerson("改列") { return refusal }
        let name = text(call, "name")
        let book: TodoBook
        switch action {
        case "add", "加", "加一列":
            guard let name else { return .failure("加一列要给 name(新列的名字)") }
            // 成没成看列数:重名时账里本来就有一列叫这个名字,按名字查「有没有」会误判成加上了
            let before = store.read().columns.count
            do {
                book = try store.modify { $0.addColumn(named: name) }
            } catch {
                return .failure("列没加上:\(error)")
            }
            guard book.columns.count == before + 1 else {
                return .failure("列「\(name)」没加上:名字空着、叫了留给「已完成」的名字,或者已经有一列叫这个名字。现在的列:\(Self.columnList(book))")
            }
            return .success("已加一列「\(name)」。现在的列:\(Self.columnList(book))")
        case "rename", "改名", "重命名":
            guard let target = text(call, "column"), let name else {
                return .failure("改列名要给 column(现在的列名)和 name(新的列名)")
            }
            guard let column = store.read().column(named: target) else { return Self.noColumn(target, in: store.read()) }
            do {
                book = try store.modify { $0.renameColumn(id: column.id, to: name) }
            } catch {
                return .failure("列「\(target)」没改名:\(error)")
            }
            guard book.columns.contains(where: { $0.id == column.id && $0.name == name.trimmingCharacters(in: .whitespacesAndNewlines) }) else {
                return .failure("列「\(target)」没改成「\(name)」:新名字空着、叫了留给「已完成」的名字,或者已经有别的列叫这个名字。现在的列:\(Self.columnList(book))")
            }
            return .success("已把「\(target)」改名为「\(name)」。现在的列:\(Self.columnList(book))")
        case "remove", "delete", "删", "删一列":
            guard let target = text(call, "column") else { return .failure("删列要给 column(要删的列名)") }
            guard let column = store.read().column(named: target) else { return Self.noColumn(target, in: store.read()) }
            let moved = store.read().items.filter { $0.columnID == column.id && !$0.isDone }.count
            do {
                book = try store.modify { $0.removeColumn(id: column.id) }
            } catch {
                return .failure("列「\(target)」没删掉:\(error)")
            }
            guard !book.columns.contains(where: { $0.id == column.id }) else {
                return .failure("只剩这一列了,删不得;要换名字用 rename。")
            }
            return .success("已删掉列「\(target)」" + (moved > 0 ? ",里面 \(moved) 条待办挪到了「\(book.columns[0].name)」" : "") + "。现在的列:\(Self.columnList(book))")
        default:
            return .failure("action 要是 add / rename / remove(给了「\(action)」)")
        }
    }
}
