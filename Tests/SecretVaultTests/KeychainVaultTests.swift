import Foundation
import Security
import Testing
@testable import SecretVault

/// 替身:字典当钥匙串,照 KeychainStoring 的合同实现(新 account 撞了要报错,不悄悄覆盖)。
/// 真钥匙串的调用本身不写单测——真机首次访问会弹系统授权,验证留给用户在设置里点的时候。
/// 这里只用 Security 的状态码常量,不调 SecItem。
private final class StubKeychain: KeychainStoring, @unchecked Sendable {
    /// 让下一次某一种操作抛错(测失败路径)
    enum Fault { case add, read, delete }

    private let lock = NSLock()
    private var items: [String: KeychainItem] = [:]
    private var fault: Fault?

    func add(_ item: KeychainItem) throws {
        lock.lock()
        defer { lock.unlock() }
        try trip(.add)
        if items[item.account] != nil { throw KeychainError(status: errSecDuplicateItem) }
        items[item.account] = item
    }

    func upsert(_ item: KeychainItem) throws {
        lock.lock()
        defer { lock.unlock() }
        items[item.account] = item
    }

    func fetchAccounts() throws -> [String] {
        lock.lock()
        defer { lock.unlock() }
        try trip(.read)
        return items.keys.sorted()
    }

    func data(forAccount account: String) throws -> Data? {
        lock.lock()
        defer { lock.unlock() }
        try trip(.read)
        return items[account]?.data
    }

    func delete(account: String) throws {
        lock.lock()
        defer { lock.unlock() }
        try trip(.delete)
        items.removeValue(forKey: account)
    }

    func inject(_ fault: Fault) {
        lock.lock()
        defer { lock.unlock() }
        self.fault = fault
    }

    /// 调用时已持有锁
    private func trip(_ kind: Fault) throws {
        if fault == kind {
            fault = nil
            throw KeychainError(status: errSecIO)
        }
    }

    // 测试用的观察口(不抛错,不受注入影响)
    func item(_ account: String) -> KeychainItem? {
        lock.lock()
        defer { lock.unlock() }
        return items[account]
    }

    var allAccounts: [String] {
        lock.lock()
        defer { lock.unlock() }
        return items.keys.sorted()
    }
}

/// 钥匙串实现的逻辑,经替身跑(ADR-0040 第 3 节第 1、7 条):account 按「类别/序号」分两类,
/// 计数是全库一支、只增不减的数控条目;行为与 InMemoryVault 对齐。
@Suite("KeychainVault", .timeLimit(.minutes(1)))
struct KeychainVaultTests {
    @Test("存与取:account 按类别/序号分开,label 与 UTF-8 内容进条目,计数跟着走")
    func storeAndResolve() async throws {
        let stub = StubKeychain()
        let vault = KeychainVault(store: stub)
        let ref = try await vault.store("sk-abc123", label: "接口的 key")
        #expect(try await vault.resolve(ref) == "sk-abc123")
        let entry = try #require(stub.item(VaultAccounts.account(for: .session, id: ref.id)))
        #expect(entry.label == "接口的 key")
        #expect(String(decoding: entry.data, as: UTF8.self) == "sk-abc123")
        let counter = try #require(stub.item(VaultAccounts.counter))
        #expect(String(decoding: counter.data, as: UTF8.self) == String(ref.id))
    }

    @Test("序号接着上一次发:同一个存取层换一个金库实例,序号不回 1")
    func counterSurvivesRestart() async throws {
        let stub = StubKeychain()
        let first = try await KeychainVault(store: stub).store("a", label: "")
        let second = try await KeychainVault(store: stub).store("b", label: "")
        #expect(second.id > first.id)
    }

    @Test("计数丢了不会悄悄覆盖:account 撞上报错,旧条目原样")
    func duplicateSurfaces() async throws {
        let stub = StubKeychain()
        try stub.add(KeychainItem(account: VaultAccounts.counter, label: "x", data: Data("4".utf8)))
        try stub.add(KeychainItem(account: "session/5", label: "旧的", data: Data("old".utf8)))
        let vault = KeychainVault(store: stub)
        await #expect(throws: KeychainError.self) {
            try await vault.store("new", label: "")
        }
        let old = try #require(stub.item("session/5"))
        #expect(String(decoding: old.data, as: UTF8.self) == "old")
    }

    @Test("计数条目不是 0 或正整数:报错,不归零重来;计数与条目都不动")
    func counterInvalid() async throws {
        for text in ["abc", "-5", ""] {
            let stub = StubKeychain()
            try stub.add(KeychainItem(account: VaultAccounts.counter, label: "x", data: Data(text.utf8)))
            await #expect(throws: VaultError.self) {
                _ = try await KeychainVault(store: stub).store("new", label: "")
            }
            #expect(stub.allAccounts == [VaultAccounts.counter], "计数内容「\(text)」")
        }
    }

    @Test("序号发到 Int 的上限:报错,计数不动")
    func idsExhausted() async throws {
        let stub = StubKeychain()
        try stub.add(KeychainItem(account: VaultAccounts.counter, label: "x", data: Data(String(Int.max).utf8)))
        await #expect(throws: VaultError.self) {
            _ = try await KeychainVault(store: stub).store("new", label: "")
        }
        let counter = stub.item(VaultAccounts.counter)
        #expect(counter.map { String(decoding: $0.data, as: UTF8.self) } == String(Int.max))
    }

    @Test("存条目时存取层抛错:错误原样抛出;计数已经前进,空出的号不复用,下一次接着发")
    func addFailsAfterCounterMoved() async throws {
        let stub = StubKeychain()
        let vault = KeychainVault(store: stub)
        stub.inject(.add)
        await #expect(throws: KeychainError.self) {
            _ = try await vault.store("first", label: "")
        }
        #expect(stub.allAccounts == [VaultAccounts.counter])
        let second = try await vault.store("second", label: "")
        #expect(second.id == 2)
        #expect(try await vault.resolve(SecretRef(id: 1)!) == nil)
    }

    @Test("读与删时存取层抛错:错误原样抛出")
    func readAndDeleteFailures() async throws {
        let stub = StubKeychain()
        let vault = KeychainVault(store: stub)
        let ref = try await vault.store("s", label: "")
        stub.inject(.read)
        await #expect(throws: KeychainError.self) {
            _ = try await vault.resolve(ref)
        }
        stub.inject(.read)
        await #expect(throws: KeychainError.self) {
            _ = try await vault.store("t", label: "")
        }
        stub.inject(.delete)
        await #expect(throws: KeychainError.self) {
            try await vault.delete(ref)
        }
    }

    @Test("删:删完取不到,再删一次不报错")
    func delete() async throws {
        let stub = StubKeychain()
        let vault = KeychainVault(store: stub)
        let ref = try await vault.store("s", label: "")
        try await vault.delete(ref)
        #expect(try await vault.resolve(ref) == nil)
        try await vault.delete(ref)
    }

    @Test("按类清:只删该类前缀的 account,计数与另一类不动")
    func deleteAllInScope() async throws {
        let stub = StubKeychain()
        let vault = KeychainVault(store: stub)
        let permanent = try await vault.storePermanent("p1", label: "")
        let session = try await vault.store("s1", label: "")
        try await vault.deleteAll(in: .session)
        #expect(try await vault.resolve(session) == nil)
        #expect(try await vault.resolve(permanent) == "p1")
        #expect(stub.allAccounts == [VaultAccounts.counter, VaultAccounts.account(for: .permanent, id: permanent.id)])
    }
}
