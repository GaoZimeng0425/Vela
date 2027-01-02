import Foundation

/// 钥匙串实现(ADR-0040 第 3 节第 1 条):条目经可注入的 `KeychainStoring` 进 macOS 钥匙串。
/// 两类条目在 account 上分开(`VaultAccounts`),序号是全库一支、只增不减的计数——
/// 满库清空之后也接着往上发,旧对话里留着的引用绝不会指到后来存进来的另一条密钥。
public actor KeychainVault: SecretVault {
    /// 记序号的那条条目的 account:自己管序号存哪的存取层要认得它
    public static let counterAccount = VaultAccounts.counter

    /// 会话类条目的 account 对应哪个引用;别的条目为 nil
    public static func sessionRef(account: String) -> SecretRef? {
        let prefix = VaultAccounts.prefix(.session)
        guard account.hasPrefix(prefix) else { return nil }
        return Int(account.dropFirst(prefix.count)).flatMap(SecretRef.init(id:))
    }

    private let store: any KeychainStoring

    public init(store: any KeychainStoring) {
        self.store = store
    }

    public func store(_ secret: String, label: String) async throws -> SecretRef {
        try await put(secret, label: label, scope: .session)
    }

    public func storePermanent(_ secret: String, label: String) async throws -> SecretRef {
        try await put(secret, label: label, scope: .permanent)
    }

    public func resolve(_ ref: SecretRef) async throws -> String? {
        // 序号全库一支,同一个号在两类里至多有一条;会话类在前,只当先后无分时有个稳的次序
        for scope in SecretScope.allCases {
            if let data = try store.data(forAccount: VaultAccounts.account(for: scope, id: ref.id)) {
                return String(decoding: data, as: UTF8.self)
            }
        }
        return nil
    }

    public func delete(_ ref: SecretRef) async throws {
        for scope in SecretScope.allCases {
            try store.delete(account: VaultAccounts.account(for: scope, id: ref.id))
        }
    }

    public func deleteAll(in scope: SecretScope) async throws {
        let prefix = VaultAccounts.prefix(scope)
        for account in try store.fetchAccounts() where account.hasPrefix(prefix) {
            try store.delete(account: account)
        }
    }

    /// 发一个新号,先写计数再存条目;account 撞上(计数被动过、备份回滚)如实报错,不覆盖
    private func put(_ secret: String, label: String, scope: SecretScope) async throws -> SecretRef {
        let last = try readCounter()
        let (next, overflow) = last.addingReportingOverflow(1)
        guard !overflow, let ref = SecretRef(id: next) else { throw VaultError.idsExhausted }
        try store.upsert(KeychainItem(account: VaultAccounts.counter, label: "金库序号", data: Data(String(ref.id).utf8)))
        try store.add(KeychainItem(account: VaultAccounts.account(for: scope, id: ref.id), label: label, data: Data(secret.utf8)))
        return ref
    }

    private func highestID() throws -> Int {
        let ids = try store.fetchAccounts().compactMap { account in
            SecretScope.allCases.lazy.compactMap { scope -> Int? in
                let prefix = VaultAccounts.prefix(scope)
                return account.hasPrefix(prefix) ? Int(account.dropFirst(prefix.count)) : nil
            }.first
        }
        return ids.max() ?? 0
    }

    /// 上次发出的序号。没有计数条目:按现存最大号接着发(第一次用就是 0)——从 1 重来的话,
    /// 空出来的旧号给了别的密钥,旧引用就指错了。有而不是 0 或正整数就报错,不猜
    private func readCounter() throws -> Int {
        guard let data = try store.data(forAccount: VaultAccounts.counter) else { return try highestID() }
        guard let last = Int(String(decoding: data, as: UTF8.self)), last >= 0 else { throw VaultError.counterInvalid }
        return last
    }
}
