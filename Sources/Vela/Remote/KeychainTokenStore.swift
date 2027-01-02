import Foundation
import RemoteBridge
import SecretVault
import Session

/// 手机配对令牌存钥匙串(ADR-0040)。`~/.vela/remote-token` 里有内容就以它为准:只有旧版本会写它(升级前的,
/// 或退回旧版又换过令牌的),搬进钥匙串、读回来对过才删;搬不成文件原样留着,手机照旧连得上
struct KeychainTokenStore: PairingTokenStoring {
    static let service = "com.gaozimeng.vela.remote-token"
    static let account = "pairing-token"

    let keychain: any KeychainStoring
    let legacyFile: URL

    func ensureToken() throws -> String {
        if let filed = try filedToken() {
            do {
                try save(filed)
                try FileManager.default.removeItem(at: legacyFile)
            } catch {
                DebugLog.write("配对令牌没从文件挪进钥匙串,先照旧用文件:\(error.localizedDescription)")
            }
            return filed
        }
        if let stored = try storedToken() { return stored }
        let token = TokenStore.newToken()
        try save(token)
        return token
    }

    func replaceToken() throws -> String {
        let token = TokenStore.newToken()
        try save(token)
        // 旧文件不能留着:下次会以它为准,换掉的令牌又活过来
        guard FileManager.default.fileExists(atPath: legacyFile.path) else { return token }
        do {
            try FileManager.default.removeItem(at: legacyFile)
        } catch {
            try Data(token.utf8).write(to: legacyFile)
        }
        return token
    }

    private func filedToken() throws -> String? {
        guard FileManager.default.fileExists(atPath: legacyFile.path) else { return nil }
        let token = try String(contentsOf: legacyFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        return token.isEmpty ? nil : token
    }

    private func storedToken() throws -> String? {
        do {
            let token = try keychain.data(forAccount: Self.account).map { String(decoding: $0, as: UTF8.self) }
            return token?.isEmpty == false ? token : nil
        } catch {
            throw TokenStoreError(message: "钥匙串里的配对令牌读不出来:\(ModelKeyError.describe(error))")
        }
    }

    private func save(_ token: String) throws {
        do {
            try keychain.upsert(KeychainItem(account: Self.account, label: "Vela 手机配对令牌", data: Data(token.utf8)))
        } catch {
            throw TokenStoreError(message: "配对令牌没存进钥匙串:\(ModelKeyError.describe(error))")
        }
        guard try storedToken() == token else { throw TokenStoreError(message: "配对令牌存进钥匙串后读回来对不上") }
    }
}
