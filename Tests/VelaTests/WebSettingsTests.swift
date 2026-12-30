import AgentCore
import CommonTools
import Foundation
import SecretVault
import Testing
import TestTempRoot
import WebAccess
@testable import Vela

@Suite("联网的设置与接线")
struct WebSettingsTests {
    @Test("默认能用;换成 Exa 要先填 key,填了下一次就有,删了又没有")
    func switching() throws {
        let name = TestTempRoot.suiteName("web")
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let settings = WebSettings(defaults: defaults, keychain: MemoryKeychain())
        #expect(settings.provider(for: .search) != nil && settings.provider(for: .fetch) != nil)
        defaults.set("exa", forKey: WebUse.search.rawValue)
        #expect(settings.provider(for: .search) == nil && settings.provider(for: .fetch) != nil)
        try settings.save(key: " exa-key ", of: .exa)
        #expect(settings.key(of: .exa) == "exa-key" && settings.provider(for: .search) != nil)
        try settings.save(key: nil, of: .exa)
        #expect(settings.provider(for: .search) == nil)
    }

    @Test("参数里有密钥引用:不换成真值,不发出去")
    func secretRefs() async throws {
        let tools = SecretResolvingTools(inner: ToolRegistry(), masker: SecretMasker(vault: InMemoryVault()))
        for (name, argument) in [("web_search", "query"), ("web_fetch", "url")] {
            let result = try await tools.execute(ToolCall(name: name, args: [argument: "x ⟦secret:1⟧"]))
            #expect(result.effect == .rejected && result.detail.contains("密钥引用"), "\(name)")
        }
    }
}
