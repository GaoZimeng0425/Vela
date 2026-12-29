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
    var createdAt: Date
    var completedAt: Date?
    /// 「今天做」标记
    var doToday: Bool

    /// 对话里用的短号
    var number: String { "t\(id)" }
    var isDone: Bool { completedAt != nil }
}

/// 删掉的待办:整条加删掉的时刻。`todo_remove` 的结果带原文、恢复用 `todo_add` 原样再加,这是第一版的「删除能撤销」
struct DeletedTodo: Codable, Equatable, Sendable {
    var item: TodoItem
    var deletedAt: Date
}

/// 一份待办账:在的、删掉的、下一条的编号
struct TodoBook: Codable, Equatable, Sendable {
    var version = 1
    var items: [TodoItem] = []
    /// 新删的排前面
    var deleted: [DeletedTodo] = []
    /// 下一条的编号(单调发、不复用)
    var nextID: Int = 1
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

    init(url: URL, redact: @escaping @Sendable (String) -> String = SecretRedactor.redact) {
        self.url = url
        self.redact = redact
        cache = Self.load(url: url)
    }

    func read() -> TodoBook {
        lock.withLock { cache }
    }

    func modify(_ change: @Sendable (inout TodoBook) -> Void) throws -> TodoBook {
        try lock.withLock {
            var draft = cache
            change(&draft)
            draft.items = draft.items.map { item in
                var clean = item
                clean.title = redact(item.title)
                clean.note = item.note.map(redact)
                return clean
            }
            try Self.write(draft, to: url)
            cache = draft
            return draft
        }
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

    /// 整份覆盖写:新建 0600,已有的一写完再收紧到 0600(盖写不改权限)
    private static func write(_ book: TodoBook, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(book)
        let manager = FileManager.default
        try manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                    attributes: [.posixPermissions: 0o700])
        guard manager.createFile(atPath: url.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        try? manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}
