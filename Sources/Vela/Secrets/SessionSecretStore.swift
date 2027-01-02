import Foundation
import SecretVault
import Session

/// 对话里认出来的密钥存哪(ADR-0040):真值进钥匙串,Vela 退了还在;发到几号写进文件,重启后接着往上发。
/// 号要是从头再来,旧对话里留着的 `⟦secret:3⟧` 就会指到新存的另一条密钥。
/// 钥匙串存不进的那一条留在内存里,这次启动照样能用。超过 `keptDays` 天没用过的清掉(同会话记录的保留期)
final class SessionSecretStore: KeychainStoring, @unchecked Sendable {
    static let service = "com.gaozimeng.vela.session-secret"
    static let keptDays = 30
    /// 启动时最多读回来盯着几条,新的优先
    private static let restoreLimit = 200

    private let counterFile: URL
    /// 每条最近一次用到是哪天(自 1970 的天数)。只有账户名与日期,没有真值
    private let usedFile: URL
    private let counterAccount: String
    /// nil = 只放内存
    private let keychain: (any KeychainStoring)?
    private let now: @Sendable () -> Date
    private let lock = NSLock()
    private var items: [String: KeychainItem] = [:]

    init(counterFile: URL, counterAccount: String = KeychainVault.counterAccount,
         keychain: (any KeychainStoring)? = nil, now: @escaping @Sendable () -> Date = Date.init) {
        self.counterFile = counterFile
        usedFile = counterFile.appendingPathExtension("used")
        self.counterAccount = counterAccount
        self.keychain = keychain
        self.now = now
    }

    func add(_ item: KeychainItem) throws {
        try lock.withLock {
            guard items[item.account] == nil else { throw KeychainError(status: errSecDuplicateItem) }
            guard let keychain else { return items[item.account] = item }
            do {
                try keychain.add(item)
                touch([item.account])
            } catch let error as KeychainError where error.status != errSecDuplicateItem {
                DebugLog.write("密钥没存进钥匙串,只在这次启动里能用:\(ModelKeyError.describe(error))")
                items[item.account] = item
            }
        }
    }

    func upsert(_ item: KeychainItem) throws {
        try lock.withLock {
            guard item.account == counterAccount else { return items[item.account] = item }
            try item.data.write(to: counterFile, options: .atomic)
        }
    }

    /// 钥匙串列不出来时只给内存里的:发新号不能因此停下,撞号由 `add` 挡
    func fetchAccounts() throws -> [String] {
        lock.withLock { Array(Set(items.keys).union(keptAccounts())) }
    }

    /// 文件不在 = 第一次用;在而读不出来要报错,不能当成第一次
    func data(forAccount account: String) throws -> Data? {
        try lock.withLock {
            guard account == counterAccount else {
                if let item = items[account] { return item.data }
                let data = try keychain?.data(forAccount: account)
                if data != nil { touch([account]) }
                return data
            }
            guard FileManager.default.fileExists(atPath: counterFile.path) else { return nil }
            return try Data(contentsOf: counterFile)
        }
    }

    func delete(account: String) throws {
        try lock.withLock {
            items.removeValue(forKey: account)
            try keychain?.delete(account: account)
        }
    }

    /// 启动时:先清掉过期的,再把留着的读出来交给换密钥那一层盯着(读这一下不算用过)
    func restore() -> [(ref: SecretRef, value: String)] {
        lock.withLock {
            guard let keychain else { return [] }
            let kept = expire(keptAccounts(), in: keychain)
            let refs = kept.compactMap { account in KeychainVault.sessionRef(account: account).map { (account, $0) } }
            return read(refs.sorted { $0.1.id < $1.1.id }.suffix(Self.restoreLimit), from: keychain)
        }
    }

    /// 读到一条出错就停:签名身份变了的话,每一条都会弹授权框,连读下去会弹上百个
    private func read(_ refs: some Sequence<(String, SecretRef)>, from keychain: any KeychainStoring)
        -> [(ref: SecretRef, value: String)] {
        var saved: [(ref: SecretRef, value: String)] = []
        for (account, ref) in refs {
            do {
                guard let data = try keychain.data(forAccount: account) else { continue }
                saved.append((ref, String(decoding: data, as: UTF8.self)))
            } catch {
                DebugLog.write("钥匙串里的密钥读不出来,剩下的不读了:\(ModelKeyError.describe(error))")
                break
            }
        }
        return saved
    }

    private func keptAccounts() -> [String] {
        do {
            return try keychain?.fetchAccounts() ?? []
        } catch {
            DebugLog.write("钥匙串里的密钥列不出来:\(ModelKeyError.describe(error))")
            return []
        }
    }

    /// 删掉过期的,返回还留着的。没有日期的(日期文件丢了)从今天算起,不删
    private func expire(_ accounts: [String], in keychain: any KeychainStoring) -> [String] {
        let used = lastUsed()
        let cutoff = today - Self.keptDays
        let stale = accounts.filter { account in
            guard KeychainVault.sessionRef(account: account) != nil, let day = used[account] else { return false }
            return day < cutoff
        }
        let deleted = Set(stale.filter { (try? keychain.delete(account: $0)) != nil })
        let kept = accounts.filter { !deleted.contains($0) }
        let dated = kept.map { ($0, used[$0] ?? today) }
        save(Dictionary(dated, uniquingKeysWith: { first, _ in first }))
        return kept
    }

    private var today: Int { Int(now().timeIntervalSince1970 / 86_400) }

    private func lastUsed() -> [String: Int] {
        guard let data = try? Data(contentsOf: usedFile) else { return [:] }
        return (try? JSONDecoder().decode([String: Int].self, from: data)) ?? [:]
    }

    private func touch(_ accounts: [String]) {
        let used = lastUsed()
        guard accounts.contains(where: { used[$0] != today }) else { return }
        save(accounts.reduce(into: used) { $0[$1] = today })
    }

    /// 写不成只是清理得不准(可能早清),不挡存取
    private func save(_ used: [String: Int]) {
        do { try JSONEncoder().encode(used).write(to: usedFile, options: .atomic) } catch {
            DebugLog.write("密钥的使用日期没写成:\(error.localizedDescription)")
        }
    }
}
