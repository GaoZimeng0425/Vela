import Foundation

/// 内存实现:给测试与没接钥匙串的场合(ADR-0040 第 3 节第 1 条)。条目与序号都在实例里,
/// 进程没了就没了;account 的形态与钥匙串一致,行为与 `KeychainVault` 对齐。
public actor InMemoryVault: SecretVault {
    private struct Entry {
        let secret: String
        let label: String
    }

    /// account → 条目,account 形态见 `VaultAccounts`
    private var entries: [String: Entry] = [:]

    /// 上次发出的序号(实例活着就是一支,只增不减)
    private var lastIssued = 0

    public init() {}

    public func store(_ secret: String, label: String) async throws -> SecretRef {
        put(secret, label: label, scope: .session)
    }

    public func storePermanent(_ secret: String, label: String) async throws -> SecretRef {
        put(secret, label: label, scope: .permanent)
    }

    public func resolve(_ ref: SecretRef) async throws -> String? {
        // 序号全库一支,同一个号在两类里至多有一条;会话类在前,只当先后无分时有个稳的次序
        for scope in SecretScope.allCases {
            if let entry = entries[VaultAccounts.account(for: scope, id: ref.id)] {
                return entry.secret
            }
        }
        return nil
    }

    public func delete(_ ref: SecretRef) async throws {
        for scope in SecretScope.allCases {
            entries.removeValue(forKey: VaultAccounts.account(for: scope, id: ref.id))
        }
    }

    public func deleteAll(in scope: SecretScope) async throws {
        let prefix = VaultAccounts.prefix(scope)
        entries = entries.filter { !$0.key.hasPrefix(prefix) }
    }

    /// 发一个新号;lastIssued 从 0 起每次加一,这里不会败,败了是代码错误
    private func put(_ secret: String, label: String, scope: SecretScope) -> SecretRef {
        lastIssued += 1
        let ref = SecretRef(id: lastIssued)!
        entries[VaultAccounts.account(for: scope, id: ref.id)] = Entry(secret: secret, label: label)
        return ref
    }
}
