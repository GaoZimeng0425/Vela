import Foundation
import Provider
import SecretVault

/// 模型 key 存取出的问题(给用户看;绝不带 key 本身)
enum ModelKeyError: LocalizedError, Equatable {
    case empty
    case invalidCharacters

    var errorDescription: String? {
        switch self {
        case .empty: return "还没填 key"
        case .invalidCharacters: return "key 只能是英文字母、数字和半角符号;检查一下是不是多粘了空格、换行或别的字"
        }
    }

    static func describe(_ error: any Error) -> String {
        if let keychain = error as? KeychainError { return "钥匙串操作失败(状态码 \(keychain.status))" }
        return (error as? ModelKeyError)?.errorDescription ?? "钥匙串操作失败"
    }
}

/// 模型 key 在钥匙串里的存取(ADR-0040、0041):按「接口地址的来源 + 供应商」存,换了主机拿不到旧 key。
/// `provider` 为 nil 是按来源存的旧条目(搬家来的供应商继续用它)。
/// 直接经 `KeychainStoring`,不经金库、不领序号
struct ModelKeyStore: Sendable {
    static let service = "com.gaozimeng.vela.model-key"

    let store: any KeychainStoring

    static func account(for endpoint: ModelEndpoint, provider: String? = nil) -> String {
        "model-key/\(endpoint.origin)" + (provider.map { "#\($0)" } ?? "")
    }

    /// 去掉两端空白后能当 key 用的样子
    static func validated(_ input: String) throws -> String {
        let key = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { throw ModelKeyError.empty }
        guard key.unicodeScalars.allSatisfy({ (0x21...0x7E).contains($0.value) }) else { throw ModelKeyError.invalidCharacters }
        return key
    }

    func save(_ input: String, for endpoint: ModelEndpoint, provider: String? = nil) throws {
        let key = try Self.validated(input)
        try store.upsert(KeychainItem(account: Self.account(for: endpoint, provider: provider),
                                      label: "Vela 模型 API key(\(endpoint.origin))", data: Data(key.utf8)))
    }

    func storedKey(for endpoint: ModelEndpoint, provider: String? = nil) throws -> String? {
        try store.data(forAccount: Self.account(for: endpoint, provider: provider)).map { String(decoding: $0, as: UTF8.self) }
    }

    func delete(for endpoint: ModelEndpoint, provider: String? = nil) throws {
        try delete(account: Self.account(for: endpoint, provider: provider))
    }

    func delete(account: String) throws {
        try store.delete(account: account)
    }
}

/// 一个接口地址该用哪个 key、从哪来的
struct ModelKeyResolution: Equatable {
    enum Source: Equatable {
        case keychain
        /// 环境变量或 ~/.zshrc 里的 ZAI_API_KEY
        case environment
    }

    let key: String?
    let source: Source?
    /// 钥匙串读失败(不是「没有」)
    var problem: String?
}

/// key 的解析:钥匙串优先;环境变量 / ~/.zshrc 的退路只给默认智谱来源的旧条目
struct ModelKeyResolver: Sendable {
    let keys: ModelKeyStore
    private let environmentKey: String?

    /// `takeEnvironmentKey` 在这里立刻调用:`APIKeys.zai` 顺带从进程环境里删掉变量,钥匙串里有 key 也不能省掉这一步
    init(keys: ModelKeyStore, takeEnvironmentKey: () -> String?) {
        self.keys = keys
        self.environmentKey = takeEnvironmentKey()
    }

    static func live(keychain: any KeychainStoring = SecItemKeychainStore(service: ModelKeyStore.service)) -> ModelKeyResolver {
        ModelKeyResolver(keys: ModelKeyStore(store: keychain), takeEnvironmentKey: { APIKeys.zai })
    }

    /// 这个来源有没有环境变量 / ~/.zshrc 的退路 key(钥匙串里存了之后,那一行就用不上了)
    func hasEnvironmentKey(for endpoint: ModelEndpoint) -> Bool {
        endpoint.origin == ModelEndpoint.default.origin && environmentKey != nil
    }

    func resolve(_ endpoint: ModelEndpoint, provider: String? = nil) -> ModelKeyResolution {
        var problem: String?
        do {
            if let stored = try keys.storedKey(for: endpoint, provider: provider), !stored.isEmpty {
                return ModelKeyResolution(key: stored, source: .keychain)
            }
        } catch {
            problem = "读不到 \(endpoint.origin) 的模型 key:\(ModelKeyError.describe(error))"
        }
        let fallback = provider == nil && hasEnvironmentKey(for: endpoint) ? environmentKey : nil
        return ModelKeyResolution(key: fallback, source: fallback == nil ? nil : .environment, problem: problem)
    }
}
