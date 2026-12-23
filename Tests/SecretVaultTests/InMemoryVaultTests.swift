import Testing
@testable import SecretVault

/// 内存金库:存、取、删与两类条目(ADR-0040 第 3 节第 7 条)。同一组行为在 KeychainVaultTests 里用替身再核一遍。
@Suite("InMemoryVault", .timeLimit(.minutes(1)))
struct InMemoryVaultTests {
    @Test("存与取:取回原值;没存的取不到")
    func storeAndResolve() async throws {
        let vault = InMemoryVault()
        let ref = try await vault.store("sk-abc123", label: "测试")
        #expect(try await vault.resolve(ref) == "sk-abc123")
        #expect(try await vault.resolve(SecretRef(id: ref.id + 99)!) == nil)
    }

    @Test("序号全库一支、只增不减:连存各得一号,两类条目不撞号,删掉也不复用")
    func idsMonotonic() async throws {
        let vault = InMemoryVault()
        let first = try await vault.store("a", label: "")
        let second = try await vault.store("b", label: "")
        let permanent = try await vault.storePermanent("c", label: "")
        #expect(first.id != second.id)
        #expect(second.id != permanent.id)
        #expect(first.id != permanent.id)
        try await vault.delete(second)
        let third = try await vault.store("d", label: "")
        #expect(third.id > second.id)
    }

    @Test("删:删完取不到;再删一次也不报错")
    func delete() async throws {
        let vault = InMemoryVault()
        let ref = try await vault.store("s", label: "")
        try await vault.delete(ref)
        #expect(try await vault.resolve(ref) == nil)
        try await vault.delete(ref)
    }

    @Test("按类清:会话条目没了,长期条目还在;反过来也一样")
    func deleteAllInScope() async throws {
        let vault = InMemoryVault()
        let session1 = try await vault.store("s1", label: "")
        let session2 = try await vault.store("s2", label: "")
        let permanent = try await vault.storePermanent("p1", label: "")
        try await vault.deleteAll(in: .session)
        #expect(try await vault.resolve(session1) == nil)
        #expect(try await vault.resolve(session2) == nil)
        #expect(try await vault.resolve(permanent) == "p1")
        try await vault.deleteAll(in: .permanent)
        #expect(try await vault.resolve(permanent) == nil)
    }
}
