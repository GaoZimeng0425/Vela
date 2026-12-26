import Foundation
import Provider
import SecretVault
import Testing
@testable import Vela

/// 内存里的钥匙串替身:测试绝不碰真钥匙串
final class MemoryKeychain: KeychainStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String: Data] = [:]
    /// 给了就让读取按这个状态码失败
    var readFailure: OSStatus?
    var writeFailure: OSStatus?
    var deleteFailure: OSStatus?
    /// 存进去那一下插一手
    var onUpsert: (@Sendable () -> Void)?

    var accounts: [String] { lock.withLock { items.keys.sorted() } }

    func add(_ item: KeychainItem) throws {
        try lock.withLock {
            guard items[item.account] == nil else { throw KeychainError(status: errSecDuplicateItem) }
            items[item.account] = item.data
        }
    }

    func upsert(_ item: KeychainItem) throws {
        if let writeFailure { throw KeychainError(status: writeFailure) }
        lock.withLock { items[item.account] = item.data }
        onUpsert?()
    }

    func fetchAccounts() throws -> [String] { accounts }

    func data(forAccount account: String) throws -> Data? {
        if let readFailure { throw KeychainError(status: readFailure) }
        return lock.withLock { items[account] }
    }

    func delete(account: String) throws {
        if let deleteFailure { throw KeychainError(status: deleteFailure) }
        lock.withLock { items[account] = nil }
    }
}

@Suite("模型 key:按来源存、退路只给默认智谱")
struct ModelKeyStoreTests {
    private let zhipu = ModelEndpoint.default

    private func endpoint(_ text: String) throws -> ModelEndpoint { try ModelEndpoint.parse(text).get() }

    private func resolver(_ keychain: MemoryKeychain, environment: String? = nil) -> ModelKeyResolver {
        ModelKeyResolver(keys: ModelKeyStore(store: keychain), takeEnvironmentKey: { environment })
    }

    @Test("按来源存:account 带来源;换了来源拿不到旧 key;同来源不同路径共用")
    func keyedByOrigin() throws {
        let keychain = MemoryKeychain()
        let keys = ModelKeyStore(store: keychain)
        try keys.save("  sk-a  ", for: try endpoint("https://a.example.com/v1"))
        #expect(keychain.accounts == ["model-key/https://a.example.com"])
        #expect(try keys.storedKey(for: try endpoint("https://a.example.com/other")) == "sk-a")
        #expect(try keys.storedKey(for: try endpoint("https://b.example.com/v1")) == nil)
        #expect(try keys.storedKey(for: try endpoint("https://a.example.com:8443/v1")) == nil)
    }

    @Test("删除只删这个来源的")
    func remove() throws {
        let keys = ModelKeyStore(store: MemoryKeychain())
        try keys.save("sk-a", for: try endpoint("https://a.example.com/v1"))
        try keys.save("sk-z", for: zhipu)
        try keys.delete(for: zhipu)
        #expect(try keys.storedKey(for: zhipu) == nil)
        #expect(try keys.storedKey(for: try endpoint("https://a.example.com/v1")) == "sk-a")
    }

    @Test("空的、中间带空白或控制字符的拒绝,什么也不存", arguments: ["", "   ", "sk a", "sk\nb", "sk\u{0007}b", "sk\u{200B}b", "sk-中文", "sk-é", "ｓk", "sk\u{7F}"])
    func invalid(key: String) {
        let keychain = MemoryKeychain()
        #expect(throws: ModelKeyError.self) { try ModelKeyStore(store: keychain).save(key, for: zhipu) }
        #expect(keychain.accounts.isEmpty)
    }

    @Test("环境变量 / zshrc 的退路只给默认智谱来源")
    func fallbackOnlyForDefault() throws {
        let resolver = resolver(MemoryKeychain(), environment: "sk-env")
        #expect(resolver.resolve(zhipu) == ModelKeyResolution(key: "sk-env", source: .environment))
        for other in ["https://api.z.ai/v1", "https://api.example.com/v1", "https://bigmodel.cn/v1"] {
            #expect(resolver.resolve(try endpoint(other)) == ModelKeyResolution(key: nil, source: nil))
        }
    }

    @Test("钥匙串优先;有钥匙串 key 时环境变量照样在建解析器时被取走一次")
    func keychainWinsAndEnvironmentStillTaken() throws {
        let keychain = MemoryKeychain()
        try ModelKeyStore(store: keychain).save("sk-kc", for: zhipu)
        var taken = 0
        let resolver = ModelKeyResolver(keys: ModelKeyStore(store: keychain), takeEnvironmentKey: {
            taken += 1
            return "sk-env"
        })
        #expect(taken == 1)
        #expect(resolver.resolve(zhipu) == ModelKeyResolution(key: "sk-kc", source: .keychain))
        #expect(taken == 1)
    }

    @Test("钥匙串读失败要报,不当没配;文案里没有 key")
    func readFailure() throws {
        let keychain = MemoryKeychain()
        keychain.readFailure = errSecAuthFailed
        let other = resolver(keychain, environment: "sk-env").resolve(try endpoint("https://api.example.com/v1"))
        #expect(other.key == nil)
        let problem = try #require(other.problem)
        #expect(problem.contains("钥匙串") && problem.contains("\(errSecAuthFailed)"))
        let fallback = resolver(keychain, environment: "sk-env").resolve(zhipu)
        #expect(fallback.key == "sk-env")
        #expect(fallback.problem != nil)
        #expect(fallback.problem?.contains("sk-env") == false)
    }
}
