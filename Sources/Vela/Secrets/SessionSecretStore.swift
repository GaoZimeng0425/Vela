import Foundation
import SecretVault

/// 对话里认出来的密钥存哪(ADR-0040):真值只在内存里,Vela 一退就没了;发到几号写进文件,重启后接着往上发。
/// 号要是从头再来,旧对话里留着的 `⟦secret:3⟧` 就会指到新存的另一条密钥。
/// 钥匙串换成苹果开发证书签名后存取通了(2026-12-24,ADR-0013),这里还没换;要换时把它换成 `SecItemKeychainStore`,别处不用动
final class SessionSecretStore: KeychainStoring, @unchecked Sendable {
    private let counterFile: URL
    private let counterAccount: String
    private let lock = NSLock()
    private var items: [String: KeychainItem] = [:]

    init(counterFile: URL, counterAccount: String = KeychainVault.counterAccount) {
        self.counterFile = counterFile
        self.counterAccount = counterAccount
    }

    func add(_ item: KeychainItem) throws {
        try lock.withLock {
            guard items[item.account] == nil else { throw KeychainError(status: errSecDuplicateItem) }
            items[item.account] = item
        }
    }

    func upsert(_ item: KeychainItem) throws {
        try lock.withLock {
            guard item.account == counterAccount else { return items[item.account] = item }
            try item.data.write(to: counterFile, options: .atomic)
        }
    }

    func fetchAccounts() throws -> [String] {
        lock.withLock { Array(items.keys) }
    }

    /// 文件不在 = 第一次用;在而读不出来要报错,不能当成第一次
    func data(forAccount account: String) throws -> Data? {
        try lock.withLock {
            guard account == counterAccount else { return items[account]?.data }
            guard FileManager.default.fileExists(atPath: counterFile.path) else { return nil }
            return try Data(contentsOf: counterFile)
        }
    }

    func delete(account: String) throws {
        lock.withLock { _ = items.removeValue(forKey: account) }
    }
}
