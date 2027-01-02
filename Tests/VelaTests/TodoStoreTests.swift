import Foundation
import Memory
import Testing
import TestTempRoot
@testable import Vela

/// 各测试共用的内存版待办存取(不落盘)
final class InMemoryTodoStore: TodoStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var book = TodoBook()

    func read() -> TodoBook {
        lock.withLock { book }
    }

    func modify(_ change: @Sendable (inout TodoBook) -> Void) throws -> TodoBook {
        lock.withLock {
            change(&book)
            return book
        }
    }
}

@Suite("TodoStore", .timeLimit(.minutes(5)))
struct TodoStoreTests {
    private func item(_ id: Int, title: String = "买牛奶", due: Date? = nil, doToday: Bool = false) -> TodoItem {
        TodoItem(id: id, title: title, note: nil, priority: nil, due: due, dueHasTime: false,
                 createdAt: Date(timeIntervalSince1970: 100), completedAt: nil, doToday: doToday)
    }

    @Test("记、列、勾掉、重开、删;删掉的进「删掉的」且带时刻")
    func roundTrip() throws {
        let store = InMemoryTodoStore()
        _ = try store.modify { $0.items.append(item(1)) }
        _ = try store.modify { $0.items.append(item(2, doToday: true)) }
        #expect(store.read().items.map(\.number) == ["t1", "t2"])

        let time = Date(timeIntervalSince1970: 500)
        _ = try store.modify { $0.items[0].completedAt = time }
        #expect(store.read().items.first?.isDone == true)
        _ = try store.modify { $0.items[0].completedAt = nil }
        #expect(store.read().items.first?.isDone == false)

        _ = try store.modify {
            if let index = $0.items.firstIndex(where: { $0.id == 1 }) {
                $0.deleted.insert(DeletedTodo(item: $0.items.remove(at: index), deletedAt: time), at: 0)
            }
        }
        let book = store.read()
        #expect(book.items.map(\.number) == ["t2"])
        #expect(book.deleted.first?.item.number == "t1")
        #expect(book.deleted.first?.deletedAt == time)
    }

    @Test("编号单调发、不复用:删掉之后再记,号接着走")
    func monotonicIDs() throws {
        let store = InMemoryTodoStore()
        var last = 0
        for _ in 0..<3 {
            let book = try store.modify {
                $0.items.append(item($0.nextID))
                $0.nextID += 1
            }
            last = book.items.last!.id
        }
        #expect(last == 3)
        _ = try store.modify {
            if let index = $0.items.firstIndex(where: { $0.id == 3 }) {
                $0.deleted.insert(DeletedTodo(item: $0.items.remove(at: index), deletedAt: .init(timeIntervalSince1970: 1)), at: 0)
            }
        }
        let book = try store.modify {
            $0.items.append(item($0.nextID))
            $0.nextID += 1
        }
        #expect(book.items.last?.id == 4)
        #expect(book.nextID == 5)
    }

    @Test("文件版:落盘 0600,重启(重开一个 store)读回的是同一份")
    func filePersistsAndPermissions() throws {
        let url = TestTempRoot.url.appendingPathComponent("todos-\(UUID().uuidString).json")
        let store = TodoFileStore(url: url)
        _ = try store.modify {
            $0.items.append(item(1, title: "交房租"))
            $0.nextID = 2
            $0.deleted.insert(DeletedTodo(item: item(99, title: "旧的"), deletedAt: .init(timeIntervalSince1970: 7)), at: 0)
        }
        let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
        let reloaded = TodoFileStore(url: url)
        #expect(reloaded.read().items.map(\.title) == ["交房租"])
        #expect(reloaded.read().deleted.first?.item.title == "旧的")
        #expect(reloaded.read().nextID == 2)
        try? FileManager.default.removeItem(at: url)
    }

    @Test("原来权限宽的文件,写一次收紧到 0600;账读得进,不会被当坏文件挪走重建")
    func tightensLoosePermissions() throws {
        let url = TestTempRoot.url.appendingPathComponent("todos-\(UUID().uuidString).json")
        // 预建合法的空账(权限宽):load 读得进,之后的写是对这份文件的真替换——
        // 若预建的内容读不进,会被挪去 broken-* 再新建,新文件本来就 0600,旧实现回归时照样绿
        try Data(#"{"version":1,"items":[],"deleted":[],"nextID":1}"#.utf8).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
        let store = TodoFileStore(url: url)
        _ = try store.modify { $0.items.append(item(1)) }
        let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
        #expect(store.read().items.map(\.id) == [1])
        let aside = url.deletingPathExtension().lastPathComponent + ".broken"
        let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: TestTempRoot.url.path))?
            .filter { $0.hasPrefix(aside) } ?? []
        #expect(leftovers.isEmpty)
        try? FileManager.default.removeItem(at: url)
    }

    @Test("升级:旧的账(没有列)读得进来——补上默认两列、条目算在第一列;挪一条、加一列后写盘,重开读回同一份(ADR-0065)")
    func upgradesBookWithoutColumns() throws {
        let url = TestTempRoot.url.appendingPathComponent("todos-\(UUID().uuidString).json")
        // 2026-12-30 的 Vela 写出来的账:version 1,没有 columns,条目没有 columnID
        let json = #"{"version":1,"items":[{"id":1,"title":"买牛奶","dueHasTime":false,"createdAt":"2026-12-30T00:00:00Z","doToday":false},{"id":2,"title":"交房租","dueHasTime":false,"createdAt":"2026-12-30T00:00:00Z","doToday":false,"completedAt":"2026-12-30T10:00:00Z"}],"deleted":[],"nextID":3}"#
        try Data(json.utf8).write(to: url, options: .atomic)
        let store = TodoFileStore(url: url)
        let book = store.read()
        #expect(book.version == TodoBook.currentVersion)
        #expect(book.columns.map(\.name) == ["收件箱", "进行中"])
        #expect(book.items.map(\.title) == ["买牛奶", "交房租"])
        let milk = try #require(book.items.first { $0.id == 1 })
        #expect(milk.columnID == nil && book.column(of: milk)?.name == "收件箱") // 没填列 = 第一列
        #expect(book.items.first { $0.id == 2 }?.isDone == true)

        let second = try #require(book.columns.last)
        _ = try store.modify { book in
            if let index = book.items.firstIndex(where: { $0.id == 1 }) { book.items[index].columnID = second.id }
            book.addColumn(named: "等待")
        }
        let reloaded = TodoFileStore(url: url).read()
        #expect(reloaded.columns.map(\.name) == ["收件箱", "进行中", "等待"])
        #expect(reloaded.items.first?.columnID == second.id)
        #expect(reloaded.column(of: reloaded.items.first ?? milk)?.name == "进行中")
        try? FileManager.default.removeItem(at: url)
    }

    @Test("列的加减改名:重名、空名、叫「已完成」的不加不改;指到已删的列算第一列;删列后里面的待办回第一列;只剩一列删不得(ADR-0065)")
    func columnOperations() throws {
        var book = TodoBook()
        #expect(book.columns.count == 2)
        let first = try #require(book.columns.first)
        let second = try #require(book.columns.last)
        // 加:已经有一列叫这个、名字空着、叫了留给「已完成」的名字,都不加;两头的空白不算。
        // 会改账的调用不能直接包在 #expect 里(它按不可变捕获),先调、再断言结果
        let duplicate = book.addColumn(named: " 收件箱 ")
        let blank = book.addColumn(named: "   ")
        let reserved = book.addColumn(named: "已完成")
        let added = book.addColumn(named: " 等待 ")
        #expect(!(duplicate || blank || reserved) && added)
        #expect(book.columns.map(\.name) == ["收件箱", "进行中", "等待"])
        let waiting = try #require(book.column(named: "等待")) // 删列按编号找,不按名字

        var inSecond = item(1)
        inSecond.columnID = second.id
        var orphan = item(2)
        orphan.columnID = "没有的列"
        book.items = [inSecond, orphan]
        #expect(book.column(of: inSecond)?.id == second.id)
        #expect(book.column(of: orphan)?.id == first.id)

        // 改名:与别的列重名、名字空着、叫「已完成」的不改
        let clash = book.renameColumn(id: second.id, to: "等待")
        let emptyName = book.renameColumn(id: second.id, to: " ")
        let reservedName = book.renameColumn(id: second.id, to: "已完成")
        let renamed = book.renameColumn(id: second.id, to: "正在办")
        #expect(!(clash || emptyName || reservedName) && renamed)
        #expect(book.columns.map(\.name) == ["收件箱", "正在办", "等待"])

        let removedSecond = book.removeColumn(id: second.id)
        #expect(removedSecond)
        #expect(book.columns.map(\.name) == ["收件箱", "等待"])
        #expect(book.items.allSatisfy { $0.columnID == nil || $0.columnID == "没有的列" }) // 里面的待办记成「没填列」
        #expect(book.items.allSatisfy { book.column(of: $0)?.id == first.id }) // 都算在第一列
        let removedWaiting = book.removeColumn(id: waiting.id)
        let removedLast = book.removeColumn(id: first.id)
        #expect(removedWaiting && !removedLast) // 只剩一列删不得
        #expect(book.columns.map(\.name) == ["收件箱"])
    }

    @Test("建 store 时清掉上次写一半留下的临时文件")
    func clearsLeftoverTempFiles() throws {
        let url = TestTempRoot.url.appendingPathComponent("todos-\(UUID().uuidString).json")
        let leftover = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        try Data("半截".utf8).write(to: leftover, options: .atomic)
        _ = TodoFileStore(url: url)
        #expect(!FileManager.default.fileExists(atPath: leftover.path))
        try? FileManager.default.removeItem(at: url)
    }

    @Test("落盘前抹密钥:标题里像密钥的串,文件里是占位符")
    func redactsSecretsBeforeWrite() throws {
        let url = TestTempRoot.url.appendingPathComponent("todos-\(UUID().uuidString).json")
        let store = TodoFileStore(url: url)
        _ = try store.modify { $0.items.append(item(1, title: "换密码 password: Hunter22abc 然后")) }
        let written = try String(contentsOf: url, encoding: .utf8)
        #expect(written.contains(SecretRedactor.placeholder))
        #expect(!written.contains("Hunter22abc"))
        #expect(store.read().items.first?.title.contains(SecretRedactor.placeholder) == true)
        try? FileManager.default.removeItem(at: url)
    }

    @Test("坏文件不悄悄盖掉:改名留着,从空账开始")
    func brokenFileMovedAside() throws {
        let url = TestTempRoot.url.appendingPathComponent("todos-\(UUID().uuidString).json")
        try "这不是 JSON".write(to: url, atomically: true, encoding: .utf8)
        let store = TodoFileStore(url: url)
        #expect(store.read().items.isEmpty)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: TestTempRoot.url.path)
            .filter { $0.hasPrefix(url.deletingPathExtension().lastPathComponent) && $0.contains("broken") }
        #expect(leftovers.count == 1)
        #expect(try String(contentsOf: TestTempRoot.url.appendingPathComponent(leftovers[0]), encoding: .utf8) == "这不是 JSON")
        try? FileManager.default.removeItem(at: url)
        try? FileManager.default.removeItem(at: TestTempRoot.url.appendingPathComponent(leftovers[0]))
    }

    // MARK: - 撤销放回与交接字段(ADR-0056)

    @Test("撤销放回:原条整条放回、编号与交接字段原样;没有可放回的返回 nil、账不动")
    func restorePutsOriginalBack() throws {
        // 纯函数:整条原样(含交接)放回、编号不变;再放没有
        var book = TodoBook()
        let original = item(5, title: "买牛奶")
        book.items = [original]
        book.nextID = 6
        book.remove(5, at: Date(timeIntervalSince1970: 10))
        #expect(book.restore(5) == original)
        #expect(book.items == [original] && book.deleted.isEmpty)
        #expect(book.restore(5) == nil && book.items == [original])

        // 走一遍 store:删了再放回,账回到删除前
        let store = InMemoryTodoStore()
        _ = try store.modify {
            $0.items = [original]
            $0.nextID = 6
        }
        _ = try store.modify { $0.remove(5, at: Date(timeIntervalSince1970: 10)) }
        #expect(store.read().items.isEmpty && store.read().deleted.first?.item.id == 5)
        let after = try store.modify { _ = $0.restore(5) }
        #expect(after.items == [original] && after.deleted.isEmpty)
        let again = try store.modify { _ = $0.restore(5) } // 已放回:没有可放回的,账不动
        #expect(again == after)
    }

    @Test("交接字段在文件里活一轮:写盘、重开 store 读回同一份")
    func handoffSurvivesRoundTrip() throws {
        let url = TestTempRoot.url.appendingPathComponent("todos-\(UUID().uuidString).json")
        let store = TodoFileStore(url: url)
        let dispatchedAt = Date(timeIntervalSince1970: 100)
        _ = try store.modify {
            var fresh = item(1, title: "买牛奶")
            fresh.handoff = TodoHandoff(taskID: "t-abc123", dispatchedAt: dispatchedAt,
                                        outcome: .failed, settledAt: Date(timeIntervalSince1970: 200))
            $0.items = [fresh]
            $0.nextID = 2
        }
        let reloaded = TodoFileStore(url: url)
        let handoff = reloaded.read().items[0].handoff
        #expect(handoff?.taskID == "t-abc123")
        #expect(handoff?.dispatchedAt == dispatchedAt)
        #expect(handoff?.outcome == .failed && handoff?.isOpen == false)
        try? FileManager.default.removeItem(at: url)
    }

    @Test("写盘广播:改一次账叫一次,带着改后的整份;写不了盘不叫(内存也不动)")
    func commitBroadcast() throws {
        let url = TestTempRoot.url.appendingPathComponent("todos-\(UUID().uuidString).json")
        let store = TodoFileStore(url: url)
        let seen = BroadcastBox()
        store.addCommitObserver { seen.append($0) }
        _ = try store.modify { $0.items.append(item(1)) }
        #expect(seen.values.count == 1)
        #expect(seen.values[0].items.map(\.id) == [1])
        // 写不了盘(父路径是个文件,建不出临时文件):modify 抛错、账不动、广播不叫(与 TodoReminderTests 同一口径)
        let blocker = TestTempRoot.url.appendingPathComponent("not-a-dir-\(UUID().uuidString)")
        try Data().write(to: blocker)
        let doomed = TodoFileStore(url: blocker.appendingPathComponent("todos.json"))
        let failedSeen = BroadcastBox()
        doomed.addCommitObserver { failedSeen.append($0) }
        #expect(throws: (any Error).self) { try doomed.modify { $0.items.append(item(2)) } }
        #expect(doomed.read().items.isEmpty)
        #expect(failedSeen.values.isEmpty)
        try? FileManager.default.removeItem(at: blocker)
        try? FileManager.default.removeItem(at: url)
    }
}

/// 广播收到的账(@Sendable 闭包里收集,锁着写)
final class BroadcastBox: @unchecked Sendable {
    private let lock = NSLock()
    private var bookValues: [TodoBook] = []
    var values: [TodoBook] { lock.withLock { bookValues } }
    func append(_ book: TodoBook) { lock.withLock { bookValues.append(book) } }
}
