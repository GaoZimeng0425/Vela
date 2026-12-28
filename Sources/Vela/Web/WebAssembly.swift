import AgentCore
import Foundation
import SecretVault
import WebAccess

/// 启动时把联网这一段接起来:读设置与 key、建现用服务,交出工具用的接口、目录的门与设置页数据
struct WebAssembly {
    let store: WebConfigStore
    let keys: WebKeyStore
    let runtime: WebRuntime
    /// 配置读坏或钥匙串读不出
    let problem: String?
    private let transport: any WebTransport
    private let watch: @Sendable (String) -> Void

    init(defaults: UserDefaults,
         keychain: any KeychainStoring = SecItemKeychainStore(service: WebKeyStore.service),
         transport: any WebTransport = URLSessionWebTransport(),
         watch: @escaping @Sendable (String) -> Void) {
        store = WebConfigStore(defaults: defaults)
        keys = WebKeyStore(store: keychain)
        self.transport = transport
        self.watch = watch
        let loaded = Self.readKeys(keys)
        // 这几条 key 没在对话里出现过,认不出来:先盯着,哪天从命令输出里冒出来照样换掉
        loaded.keys.values.forEach(watch)
        problem = store.load() == .broken ? WebConfigError.broken.errorDescription : loaded.problem
        runtime = WebRuntime(config: store.effective, keys: loaded.keys, transport: transport)
    }

    static func readKeys(_ store: WebKeyStore) -> (keys: [String: String], problem: String?) {
        var keys: [String: String] = [:]
        var problem: String?
        for service in WebService.all {
            do {
                keys[service.id] = try store.key(for: service.id)
            } catch {
                problem = "读不到 \(service.name) 的 key:\(ModelKeyError.describe(error))"
            }
        }
        return (keys, problem)
    }

    func gated(_ tools: any ToolExecuting) -> any ToolExecuting {
        WebGatedTools(inner: tools, access: runtime)
    }

    @MainActor
    func settings() -> WebSettingsModel {
        WebSettingsModel(store: store, keys: keys, transport: transport, problem: problem) { [runtime, watch] config, keys in
            keys.values.forEach(watch)
            runtime.apply(config, keys: keys)
        }
    }
}
