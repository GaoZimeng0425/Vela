import Foundation
import SecretVault
import WebAccess

/// 联网的设置(ADR-0048):选了哪家、RustXNG 的地址在 UserDefaults,key 在钥匙串每家一条。每次调用现读,改了下一次就生效
struct WebSettings: @unchecked Sendable {
    static let addressKey = "vela.web.rustxng"

    /// UserDefaults 本身线程安全
    var defaults = UserDefaults.standard
    var keychain: any KeychainStoring = SecItemKeychainStore(service: "com.gaozimeng.vela.web-key")

    func provider(for use: WebUse) -> (any WebProvider)? {
        provider(of: defaults.string(forKey: use.rawValue).flatMap(WebService.init) ?? .parallel)
    }

    func provider(of service: WebService) -> (any WebProvider)? {
        let address = defaults.string(forKey: Self.addressKey) ?? ""
        return service.provider(key: key(of: service), address: address.isEmpty ? WebService.rustxngAddress : address)
    }

    func key(of service: WebService) -> String? {
        (try? keychain.data(forAccount: "web-key/\(service.id)")).map { String(decoding: $0, as: UTF8.self) }
    }

    /// nil 是删掉
    func save(key: String?, of service: WebService) throws {
        let account = "web-key/\(service.id)"
        guard let key else { return try keychain.delete(account: account) }
        let data = Data(try ModelKeyStore.validated(key).utf8)
        try keychain.upsert(KeychainItem(account: account, label: "Vela 联网 API key(\(service.name))", data: data))
    }
}
