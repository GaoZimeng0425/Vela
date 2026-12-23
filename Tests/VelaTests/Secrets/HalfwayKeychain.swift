import Foundation
import Memory
import SecretVault

/// 第一条存得进、第二条起存不进的钥匙串(内存替身):看存到一半没成时有没有留下半截
final class HalfwayKeychain: KeychainStoring, @unchecked Sendable {
    let inner = MemoryKeychain()
    private let lock = NSLock()
    private var stored: [String] = []

    /// 存进去过的(后来又拿走的也算):用来确认真的走到了一半
    var written: [String] { lock.withLock { stored } }

    func upsert(_ item: KeychainItem) throws {
        try lock.withLock {
            guard stored.isEmpty else { throw KeychainError(status: errSecInteractionNotAllowed) }
            stored.append(item.account)
        }
        try inner.upsert(item)
    }

    func add(_ item: KeychainItem) throws { try inner.add(item) }
    func fetchAccounts() throws -> [String] { try inner.fetchAccounts() }
    func data(forAccount account: String) throws -> Data? { try inner.data(forAccount: account) }
    func delete(account: String) throws { try inner.delete(account: account) }
}
