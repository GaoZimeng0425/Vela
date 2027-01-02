import Foundation
import SecretVault
import Testing
import TestTempRoot
@testable import Vela

/// 配对令牌搬进钥匙串、对话里认出来的密钥退出后还在(ADR-0040 批次 3)。钥匙串都用替身
@Suite("密钥落钥匙串", .timeLimit(.minutes(5)))
struct SecretPersistenceTests {
    /// 假的;拆开写是为了不被提交时的密钥检查当真
    private static let token = "sk-ant-" + "api03-AbCdEfGhIjKlMnOpQrStUv"

    private static func file(_ name: String) -> URL {
        TestTempRoot.url.appending(path: name + "-" + UUID().uuidString)
    }

    private static func masker(_ counter: URL, _ keychain: MemoryKeychain, now: Date = Date()) -> SecretMasker {
        let store = SessionSecretStore(counterFile: counter, keychain: keychain, now: { now })
        return SecretMasker(vault: KeychainVault(store: store), restore: { store.restore() })
    }

    @Test("旧文件里的配对令牌挪进钥匙串:还是那一份,文件删掉")
    func pairingTokenMoves() throws {
        let file = Self.file("remote-token")
        try Data("paired-token\n".utf8).write(to: file)
        let keychain = MemoryKeychain()
        let tokens = KeychainTokenStore(keychain: keychain, legacyFile: file)

        #expect(try tokens.ensureToken() == "paired-token")
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(try tokens.ensureToken() == "paired-token")

        let replaced = try tokens.replaceToken()
        #expect(replaced != "paired-token")
        #expect(try tokens.ensureToken() == replaced)
    }

    @Test("钥匙串存不进:照旧用文件,原件不动;读不出来又没有文件:报错,不另发一份")
    func pairingTokenSurvivesKeychainFailure() throws {
        let file = Self.file("remote-token")
        try Data("paired-token".utf8).write(to: file)
        let keychain = MemoryKeychain()
        keychain.writeFailure = errSecInteractionNotAllowed
        let tokens = KeychainTokenStore(keychain: keychain, legacyFile: file)
        #expect(try tokens.ensureToken() == "paired-token")
        #expect(try String(contentsOf: file, encoding: .utf8) == "paired-token")

        keychain.writeFailure = nil
        keychain.readFailure = errSecAuthFailed
        let orphan = KeychainTokenStore(keychain: keychain, legacyFile: Self.file("remote-token"))
        #expect(throws: (any Error).self) { try orphan.ensureToken() }
        #expect(keychain.accounts.isEmpty)
    }

    @Test("Vela 退了再开:旧引用解得开,命令单独打印出来的那条照样换掉")
    func secretsSurviveRestart() async throws {
        let (counter, keychain) = (Self.file("secret-counter"), MemoryKeychain())
        #expect(await Self.masker(counter, keychain).mask("key \(Self.token)") == "key ⟦secret:1⟧")

        let after = Self.masker(counter, keychain)
        #expect(await after.mask("输出:\(Self.token)") == "输出:⟦secret:1⟧")
        #expect(await after.value(of: try #require(SecretRef(id: 1))) == Self.token)
    }

    @Test("超过 30 天没用的清掉,号不再发给别的密钥;计数文件丢了也接着往上发")
    func oldSecretsExpire() async throws {
        let (counter, keychain) = (Self.file("secret-counter"), MemoryKeychain())
        let start = Date()
        _ = await Self.masker(counter, keychain, now: start).mask("key \(Self.token)")

        let later = Self.masker(counter, keychain, now: start.addingTimeInterval(32 * 86_400))
        #expect(await later.value(of: try #require(SecretRef(id: 1))) == nil)
        #expect(keychain.accounts.isEmpty)
        #expect(await later.mask("password=An0therOne!") == "password=⟦secret:2⟧")

        try FileManager.default.removeItem(at: counter)
        #expect(await Self.masker(counter, keychain).mask("password=Th1rdSecret!") == "password=⟦secret:3⟧")
    }

    @Test("钥匙串存不进:这次启动里照样能用")
    func keychainFailureKeepsSecretInMemory() async throws {
        final class Refusing: KeychainStoring, @unchecked Sendable {
            func add(_: KeychainItem) throws { throw KeychainError(status: errSecInteractionNotAllowed) }
            func upsert(_: KeychainItem) throws {}
            func fetchAccounts() throws -> [String] { [] }
            func data(forAccount _: String) throws -> Data? { nil }
            func delete(account _: String) throws {}
        }
        let store = SessionSecretStore(counterFile: Self.file("secret-counter"), keychain: Refusing())
        let masker = SecretMasker(vault: KeychainVault(store: store))
        #expect(await masker.mask("key \(Self.token)") == "key ⟦secret:1⟧")
        #expect(await masker.value(of: try #require(SecretRef(id: 1))) == Self.token)
    }
}
