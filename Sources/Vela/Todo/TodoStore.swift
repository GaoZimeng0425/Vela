import Foundation
import Memory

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

    init(id: String = UUID().uuidString, name: String) {
        self.id = id
        self.name = name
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
    /// 账的格式版本:2 起有列(ADR-0065),读 v1 的文件时补默认两列
    static let currentVersion = 2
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

/// 待办的存取入口(ADR-0052 第 1 条):工具在执行器线程跑、面板以后在主线程读,读写都走同一个实现
protocol TodoStoring: Sendable {
    /// 现在整份是什么
    func read() -> TodoBook
    /// 锁内改、改完落盘,返回改后的整份;写不了盘整份不收(内存也不动),抛给调用者
    func modify(_ change: @Sendable (inout TodoBook) -> Void) throws -> TodoBook
}

/// `~/.vela/todos.json`(0600)的读写,Vela 是唯一的写入方。落盘前把像密钥的字符串抹掉(与笔记同一套 `SecretRedactor`);
/// 读不出账的坏文件先改名留着(`todos.broken-….json`),从空账开始——不悄悄盖掉
final class TodoFileStore: TodoStoring, @unchecked Sendable {
    let url: URL
    private let lock = NSLock()
    private var cache: TodoBook
    private let redact: @Sendable (String) -> String
    /// 写盘成功后逐个叫(在锁外、按登记先后,ADR-0056 第 6 条把单个闭包改成了小广播):到点提醒的重排与面板刷新都接这里。
    /// 写不了盘不叫(与现在一致)
    private var commitObservers: [@Sendable (TodoBook) -> Void] = []

    /// 订阅账的变化(多个订阅方各自一条,按登记先后叫);不做退订:订阅方与 store 同寿
    func addCommitObserver(_ observer: @escaping @Sendable (TodoBook) -> Void) {
        lock.withLock { commitObservers.append(observer) }
    }

    init(url: URL, redact: @escaping @Sendable (String) -> String = SecretRedactor.redact) {
        self.url = url
        self.redact = redact
        RegularFile.removeLeftovers(of: url) // 上次写一半崩在改名前留下的临时文件(照 HookMounting / MCPMounting 的惯例)
        cache = Self.load(url: url)
    }

    func read() -> TodoBook {
        lock.withLock { cache }
    }

    func modify(_ change: @Sendable (inout TodoBook) -> Void) throws -> TodoBook {
        let committed = try lock.withLock {
            var draft = cache
            change(&draft)
            draft.items = draft.items.map { item in
                var clean = item
                clean.title = redact(item.title)
                clean.note = item.note.map(redact)
                return clean
            }
            draft.columns = draft.columns.map { column in // 列名也是用户给的字符串(ADR-0065)
                var clean = column
                clean.name = redact(column.name)
                return clean
            }
            try Self.write(draft, to: url)
            cache = draft
            return draft
        }
        let observers = lock.withLock { commitObservers } // 锁内快照,锁外逐个叫
        observers.forEach { $0(committed) }
        return committed
    }

    /// 读盘:还没有就是空账;读不出先把原文件挪到一边,返回空账(挪不动才原样空账,第一次写会盖掉——记进「没做的」)
    static func load(url: URL) -> TodoBook {
        guard let data = try? Data(contentsOf: url) else { return TodoBook() }
        do {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return try decoder.decode(TodoBook.self, from: data)
        } catch {
            let aside = url.deletingPathExtension().appendingPathExtension("broken-\(Int(Date().timeIntervalSince1970)).json")
            try? FileManager.default.moveItem(at: url, to: aside)
            return TodoBook()
        }
    }

    /// 整份覆盖写,照 `RegularFile` 原子写:同目录临时文件创建即 0600 → fsync → 改名覆盖 → fsync 目录——
    /// 写到一半进程被杀也不留半截文件;替换出来的就是 0600(临时文件按 0600 建的),原来权限宽也一并收紧
    private static func write(_ book: TodoBook, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try RegularFile.write(try encoder.encode(book), to: url, mode: 0o600)
    }
}
