import Foundation
import SecretVault

/// 联网服务的 key:只在钥匙串,每家一条,来回切换不用重填(ADR-0048 第 6 条,同 ModelKeyStore)
struct WebKeyStore: Sendable {
    static let service = "com.gaozimeng.vela.web-key"

    let store: any KeychainStoring

    static func account(_ serviceID: String) -> String { "web-key/\(serviceID)" }

    func save(_ input: String, for serviceID: String) throws {
        let key = try ModelKeyStore.validated(input)
        try store.upsert(KeychainItem(account: Self.account(serviceID), label: "Vela 联网 API key(\(serviceID))",
                                      data: Data(key.utf8)))
    }

    func key(for serviceID: String) throws -> String? {
        try store.data(forAccount: Self.account(serviceID)).map { String(decoding: $0, as: UTF8.self) }
    }

    func delete(for serviceID: String) throws {
        try store.delete(account: Self.account(serviceID))
    }
}
