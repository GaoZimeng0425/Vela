import Foundation
import Memory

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
                clean.tags = item.tags.map { $0.map(redact) }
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
