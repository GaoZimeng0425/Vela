import Foundation

/// 待办的优先级
enum TodoPriority: String, Codable, Sendable, CaseIterable {
    case high
    case medium
    case low

    /// 给人看的写法
    var label: String {
        switch self {
        case .high: "高"
        case .medium: "中"
        case .low: "低"
        }
    }

    /// 模型的写法都认:高 / 中 / 低与 high / medium / low
    init?(accepting text: String) {
        let lowered = text.lowercased()
        if let matched = Self.allCases.first(where: { $0.rawValue == lowered }) {
            self = matched
        } else if let matched = Self.allCases.first(where: { $0.label == text }) {
            self = matched
        } else {
            return nil
        }
    }
}

/// 一条待办(ADR-0052):编号单调发、不复用;到期可以只有日期(`dueHasTime` 区分,那时 `due` 是那天 0 点)
struct TodoItem: Codable, Equatable, Sendable {
    let id: Int
    var title: String
    var note: String?
    var priority: TodoPriority?
    var due: Date?
    /// 到期带不带时刻
    var dueHasTime: Bool
    /// 提前几分钟再提醒一次;不提前为 nil
    var remindBefore: Int?
    var createdAt: Date
    var completedAt: Date?
    /// 「今天做」标记
    var doToday: Bool
    /// 交给 Vela 的交接(ADR-0056 第 9 条);没交出去为 nil。程序记,不靠模型转述
    var handoff: TodoHandoff?
    /// 在看板的哪一列(ADR-0065):`TodoColumn.id`。没填、或指到已删的列,算在第一列
    var columnID: String?
    /// 标签(不带 #);没有就是 nil,不存空数组
    var tags: [String]?
    /// 重复规则:勾掉时程序接着记下一条(`TodoBook.complete`)
    var repeats: TodoRepeat?
    /// 勾掉时接着记下的那一条的编号;重开时据此收回
    var followUpID: Int?
    /// 勾掉时交给下一条之前的规则:重开收回时还给这一条,也据此认出下一条动没动过
    var followUpRule: TodoRepeat?
    /// 手动排序的名次(列的排序是「手动」时按它排)
    var rank: Int?

    /// 对话里用的短号
    var number: String { "t\(id)" }
    var isDone: Bool { completedAt != nil }
}

/// 看板的一列(ADR-0065):名字由用户定,顺序就是 `TodoBook.columns` 里的顺序。编号是随机串、不复用——
/// 删掉的列不回收编号,免得新列接上旧列的条目
struct TodoColumn: Codable, Equatable, Sendable, Identifiable {
    /// 看板最后那列虚拟的「已完成」的名字,留作保留名:用户定的列不能叫它(评审建议 1,免得两列同名)
    static let doneName = "已完成"

    var id: String
    var name: String
    /// 看板上这一列按什么排;nil = 按到期
    var sort: TodoSort?

    init(id: String = UUID().uuidString, name: String, sort: TodoSort? = nil) {
        self.id = id
        self.name = name
        self.sort = sort
    }
}

extension TodoBook {
    /// 没做完的条数(对话窗口输入卡片上方的待办胶囊写它)
    var openCount: Int { items.filter { !$0.isDone }.count }

    // MARK: - 列(ADR-0065;面板与工具共用这一份)

    /// 按名字找列(名字两头的空白不算)
    func column(named name: String) -> TodoColumn? {
        columns.first { $0.name == name.trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    /// 一条待办所在的那一列:没填、或指到已删的列,算第一列
    func column(of item: TodoItem) -> TodoColumn? {
        item.columnID.flatMap { id in columns.first { $0.id == id } } ?? columns.first
    }

    /// 加一列,排在最后。名字空的、重名的、叫「已完成」的不加,返回 false
    @discardableResult
    mutating func addColumn(named name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != TodoColumn.doneName, column(named: trimmed) == nil else { return false }
        columns.append(TodoColumn(name: trimmed))
        return true
    }

    /// 改列名:名字空的、与别的列重名的、叫「已完成」的不改,返回 false
    @discardableResult
    mutating func renameColumn(id: String, to name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != TodoColumn.doneName,
              !columns.contains(where: { $0.id != id && $0.name == trimmed }),
              let index = columns.firstIndex(where: { $0.id == id }) else { return false }
        columns[index].name = trimmed
        return true
    }

    /// 删一列:里面的待办挪到第一列(记成「没填列」)。只剩一列不删,返回 false
    @discardableResult
    mutating func removeColumn(id: String) -> Bool {
        guard columns.count > 1, columns.contains(where: { $0.id == id }) else { return false }
        columns.removeAll { $0.id == id }
        for index in items.indices where items[index].columnID == id { items[index].columnID = nil }
        return true
    }

    /// 删掉一条:整条移进 deleted(新删的排前面),编号不复用。没有这条的不动
    mutating func remove(_ id: Int, at time: Date) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        deleted.insert(DeletedTodo(item: items.remove(at: index), deletedAt: time), at: 0)
    }

    /// 撤销删除(ADR-0056 第 7 条):最近删掉的那条**原条**放回,编号不变、交接字段原样(放回后的收尾由交接协调器看板补)。
    /// 没有可放回的为 nil
    mutating func restore(_ id: Int) -> TodoItem? {
        guard let index = deleted.firstIndex(where: { $0.item.id == id }) else { return nil }
        let item = deleted.remove(at: index).item
        items.append(item)
        return item
    }
}

/// 删掉的待办:整条加删掉的时刻。`todo_remove` 的结果带原文、恢复用 `todo_add` 原样再加,这是第一版的「删除能撤销」
struct DeletedTodo: Codable, Equatable, Sendable {
    var item: TodoItem
    var deletedAt: Date
}

/// 一份待办账:列、在的、删掉的、下一条的编号
struct TodoBook: Codable, Equatable, Sendable {
    /// 账的格式版本:2 起有列(ADR-0065),读 v1 的文件时补默认两列;
    /// 3 起有标签、重复、手动名次与列的排序(ADR-0056「面板里打字」一节),新键都可缺省,旧账照读
    static let currentVersion = 3
    var version = TodoBook.currentVersion
    /// 看板的列(ADR-0065),至少一列
    var columns: [TodoColumn] = TodoBook.defaultColumns
    var items: [TodoItem] = []
    /// 新删的排前面
    var deleted: [DeletedTodo] = []
    /// 下一条的编号(单调发、不复用)
    var nextID: Int = 1

    /// 没自己定过列时的两列:新记的进「收件箱」,在办的挪去「进行中」(与 DSH 的 pending / in_progress 同一个意思)
    static let defaultColumns = [TodoColumn(name: "收件箱"), TodoColumn(name: "进行中")]
}

extension TodoBook {
    private enum CodingKeys: String, CodingKey { case version, columns, items, deleted, nextID }

    /// v1 的账没有列(`columns` 与条目的 `columnID` 都不存在):补默认两列,条目算在第一列(ADR-0065)。
    /// 其余键照旧必须在(与合成解码一个口径);`version` 只写不读,读进来的都按当前的版本记账(旧代码也从不看它)。
    /// 编码仍由编译器合成;放在扩展里,成员初始化器(`TodoBook(items:)`)才不会没
    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        _ = try container.decodeIfPresent(Int.self, forKey: .version) // 键在、值不对也当坏文件,与别处一致
        columns = try container.decodeIfPresent([TodoColumn].self, forKey: .columns) ?? []
        items = try container.decode([TodoItem].self, forKey: .items)
        deleted = try container.decode([DeletedTodo].self, forKey: .deleted)
        nextID = try container.decode(Int.self, forKey: .nextID)
        if columns.isEmpty { columns = Self.defaultColumns }
        version = Self.currentVersion
    }
}
