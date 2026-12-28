import AgentCore
import CommonTools
import Foundation
import SecretVault
import Session
import Testing
import WebAccess
@testable import Vela

private struct NoNetwork: WebTransport {
    var status = 200
    func send(_ request: URLRequest) async throws -> WebResponse {
        WebResponse(status: status, body: Data(#"{"results":[]}"#.utf8))
    }
}

private func freshDefaults() throws -> UserDefaults {
    let name = "vela.test.web.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: name))
    defaults.removePersistentDomain(forName: name)
    return defaults
}

private final class Seen: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String] = []
    var all: [String] { lock.withLock { values } }
    func add(_ value: String) { lock.withLock { values.append(value) } }
}

@MainActor
@Suite("联网的接线:设置、key、目录", .timeLimit(.minutes(1)))
struct WebWiringTests {
    private func service(_ id: String) throws -> WebService { try #require(WebService.named(id)) }

    private func names(_ web: WebAssembly) -> [String] {
        web.gated(ToolRegistry(web: web.runtime)).specs.map(\.name).filter { $0.hasPrefix("web_") }
    }

    @Test("没设置过两项都是 Parallel;选「不用」或缺 key 的那个工具不在目录里、调用被拒;填上下一次就有")
    func catalog() async throws {
        let watched = Seen()
        let keychain = MemoryKeychain()
        let web = WebAssembly(defaults: try freshDefaults(), keychain: keychain, transport: NoNetwork(),
                              watch: { watched.add($0) })
        let settings = web.settings()
        #expect(settings.config == .standard)
        #expect(names(web) == ["web_fetch", "web_search"])
        settings.setSearch(WebConfig.off)
        settings.setFetch("exa")
        #expect(names(web).isEmpty)
        #expect(settings.missing("exa") == "Exa 缺 key,填上才能用")
        let refused = try await web.gated(ToolRegistry(web: web.runtime))
            .execute(ToolCall(name: "web_fetch", args: ["url": "https://a.com"]))
        #expect(!refused.ok)
        try settings.save(try service("exa"), key: " exa-key-123 ", address: "")
        #expect(names(web) == ["web_fetch"])
        #expect(web.runtime.fetchProvider()?.serviceID == "exa")
        #expect(keychain.accounts == ["web-key/exa"])
        #expect(watched.all.contains("exa-key-123"))
        settings.remove(try service("exa"))
        #expect(names(web).isEmpty && keychain.accounts.isEmpty)
    }

    @Test("换选择后下一次调用用新的;地址不合规矩的 RustXNG 不给用")
    func switching() throws {
        let web = WebAssembly(defaults: try freshDefaults(), keychain: MemoryKeychain(), transport: NoNetwork(), watch: { _ in })
        let settings = web.settings()
        settings.setSearch("rustxng")
        #expect(web.runtime.searchProvider()?.serviceID == "rustxng")
        #expect(throws: WebConfigError.badAddress) {
            try settings.save(try service("rustxng"), key: "", address: "http://192.168.1.5:29483")
        }
        #expect(web.runtime.searchProvider()?.serviceID == "rustxng")
        settings.setSearch("firecrawl")
        #expect(web.runtime.searchProvider()?.serviceID == "firecrawl")
    }

    @Test("存着的设置读坏了:原文不动,两项都关;另存之后从默认开始")
    func broken() throws {
        let defaults = try freshDefaults()
        defaults.set("{oops", forKey: WebConfigStore.key)
        let web = WebAssembly(defaults: defaults, keychain: MemoryKeychain(), transport: NoNetwork(), watch: { _ in })
        #expect(web.problem != nil && names(web).isEmpty)
        let settings = web.settings()
        settings.setSearch("parallel")
        #expect(defaults.string(forKey: WebConfigStore.key) == "{oops")
        #expect(throws: WebConfigError.broken) { try settings.save(try service("exa"), key: "k", address: "") }
        settings.discardBroken()
        #expect(defaults.string(forKey: WebConfigStore.brokenKey) == "{oops")
        #expect(settings.config == .standard && names(web) == ["web_fetch", "web_search"])
    }

    @Test("测试:通了记用时,失败写原因,缺 key 不发请求")
    func testing() async throws {
        let settings = WebAssembly(defaults: try freshDefaults(), keychain: MemoryKeychain(), transport: NoNetwork(status: 401),
                                   watch: { _ in }).settings()
        await settings.test(try service("exa"))
        #expect(settings.tests["exa"] == .failed("还没填 key"))
        await settings.test(try service("exa"), key: "typed")
        let why = "Exa:key 不对或没有权限(HTTP 401)"
        #expect(settings.draftTests["exa"] == .done(search: .failed(why), fetch: .failed(why)))
    }

    @Test("参数里有密钥引用:当场拒绝,绝不换成真值")
    func secretRefs() async throws {
        let registry = SecretResolvingTools(inner: ToolRegistry(), masker: SecretMasker(vault: InMemoryVault()))
        for (name, argument) in [("web_search", "query"), ("web_fetch", "url")] {
            let result = try await registry.execute(ToolCall(name: name, args: [argument: "x ⟦secret:1⟧"]))
            #expect(result.effect == .rejected && result.detail.contains("密钥引用"), "\(name)")
        }
    }

    @Test("对话里的叫法与图标")
    func wording() {
        #expect(ToolActivity.action(of: "web_search") == "搜索网页" && ToolActivity.action(of: "web_fetch") == "读网页")
        #expect(ChatToolCategory.of(toolName: "web_search") == .lookUp && ChatToolCategory.of(toolName: "web_fetch") == .lookUp)
        #expect(AgentProfile.planningTools.isSuperset(of: ["web_search", "web_fetch"]))
        #expect(SettingsPage.web.title == "联网" && SettingsPage.allCases.firstIndex(of: .web)
            == SettingsPage.allCases.firstIndex(of: .models).map { $0 + 1 })
    }
}
