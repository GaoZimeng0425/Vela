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
        try lock.withLock {
            change(&book)
            return book
        }
    }
}

@Suite("TodoStore", .timeLimit(.minutes(1)))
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
}
