import AgentCore
import CommonTools
import Foundation
import SecretVault
import Session
import Testing
import WebAccess
@testable import Vela

private final class Recording: WebTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var sent: [URLRequest] = []
    var requests: [URLRequest] { lock.withLock { sent } }

    func send(_ request: URLRequest) async throws -> WebResponse {
        lock.withLock { sent.append(request) }
        return WebResponse(status: 200, body: Data(#"{"success":true,"results":[{"text":"正文","raw_content":"正文"}]}"#.utf8))
    }
}

private struct Echo: ToolExecuting {
    let text: String
    let specs: [ToolSpec] = []
    func execute(_ call: ToolCall) async throws -> ToolResult { .success(text) }
}

private func freshDefaults() throws -> UserDefaults {
    let name = "vela.test.web.review.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: name))
    defaults.removePersistentDomain(forName: name)
    return defaults
}

/// 现编一个长得像 GitHub 令牌的串
private func token(_ index: Int) -> String {
    "ghp_" + "Ab3dE5gH7jK9mN1pQ3sT5vW7yZ9bC1" + String(format: "%06d", index)
}

@MainActor
@Suite("联网:评审补的接线", .timeLimit(.minutes(2)))
struct WebReviewWiringTests {
    private let transport = Recording()

    private func assembly(_ defaults: UserDefaults? = nil) throws -> WebAssembly {
        WebAssembly(defaults: try defaults ?? freshDefaults(), keychain: MemoryKeychain(), transport: transport, watch: { _ in })
    }

    private func tools(_ web: WebAssembly) -> any ToolExecuting {
        web.workerTools(masker: SecretMasker(vault: InMemoryVault())) { ToolRegistry(web: $0) }
    }

    private func names(_ tools: any ToolExecuting) -> [String] {
        tools.specs.map(\.name).filter { $0.hasPrefix("web_") }
    }

    @Test("装配:注册表带联网、没配好的过滤、密钥引用拒绝,三层都在;gating 套得上")
    func layers() async throws {
        let web = try assembly()
        let layered = tools(web)
        #expect(names(layered) == ["web_fetch", "web_search"])
        let refused = try await layered.execute(ToolCall(name: "web_search", args: ["query": "⟦secret:1⟧"]))
        #expect(refused.effect == .rejected && refused.detail.contains("密钥引用"))
        web.settings().setSearch(WebConfig.off)
        #expect(names(layered) == ["web_fetch"])
        let gated = web.workerTools(masker: SecretMasker(vault: InMemoryVault()), gating: { _ in Echo(text: "套上了") }) {
            ToolRegistry(web: $0)
        }
        #expect(try await gated.execute(ToolCall(name: "look", args: [:])).detail == "套上了")
    }

    @Test("参数里认出真密钥就拒绝,话里不带密钥,不发请求", arguments: [
        ("web_search", "query", "查 \(token(1))"),
        ("web_fetch", "url", "https://a.com/?k=\(token(2))"),
        ("web_fetch", "url", "https://a.com/?k=" + token(3).replacingOccurrences(of: "_", with: "%5F")),
    ])
    func realSecrets(tool: String, argument: String, value: String) async throws {
        let result = try await tools(try assembly()).execute(ToolCall(name: tool, args: [argument: value]))
        #expect(result.effect == .rejected && result.detail.contains("密钥"))
        #expect(!result.detail.contains("Ab3dE5gH"))
        #expect(transport.requests.isEmpty)
    }

    @Test("普通搜索词里提到密钥、密码这些词,照样能搜", arguments: [
        "密钥 RSA2048 够不够安全", "私钥 ed25519 怎么生成", "密码 SHA256 加盐",
        "what token is base64url", "password is PBKDF2 hashed meaning",
    ])
    func plainQueries(query: String) async throws {
        let result = try await tools(try assembly()).execute(ToolCall(name: "web_search", args: ["query": query]))
        #expect(result.effect != .rejected, "\(result.detail)")
        #expect(transport.requests.count == 1)
    }

    @Test("搜索词里已知的密钥值、固定样子的令牌照样拒;网址仍用整套规则")
    func stillRefused() async throws {
        let masker = SecretMasker(vault: InMemoryVault())
        let mine = "Tr0ub4dor-3xQ9zzLm4"
        _ = await masker.mask("password=\(mine)")
        let layered = assemblyTools(try assembly(), masker: masker)
        for query in ["查 \(mine) 是什么", "sk-proj-" + String(repeating: "Ab3d", count: 8), "查 \(token(4))",
                      "-----BEGIN PRIVATE KEY-----"] {
            let result = try await layered.execute(ToolCall(name: "web_search", args: ["query": query]))
            #expect(result.effect == .rejected, "\(query)")
        }
        let url = ToolCall(name: "web_fetch", args: ["url": "https://a.com/?password=Hunter22abc"])
        #expect(try await layered.execute(url).effect == .rejected)
        #expect(transport.requests.isEmpty)
    }

    private func assemblyTools(_ web: WebAssembly, masker: SecretMasker) -> any ToolExecuting {
        web.workerTools(masker: masker) { ToolRegistry(web: $0) }
    }

    @Test("用没保存的 key 试过,清空再测:面板看这一次的结果")
    func retest() async throws {
        let settings = try assembly().settings()
        let exa = try #require(WebService.named("exa"))
        await settings.test(exa, key: "typed")
        #expect(settings.draftTests["exa"] != nil)
        await settings.test(exa)
        #expect(settings.draftTests["exa"] == nil && settings.tests["exa"] == .failed("还没填 key"))
    }

    @Test("多层编码、夹着坏转义的令牌,两个工具都拒", arguments: ["web_search", "web_fetch"])
    func layeredSecrets(tool: String) async throws {
        let doubled = token(5).replacingOccurrences(of: "_", with: "%255F")
        let broken = "%zz&k=" + token(6).replacingOccurrences(of: "_", with: "%5F")
        for value in [doubled, broken] {
            let argument = tool == "web_search" ? ["query": "查 " + value] : ["url": "https://a.com/?q=" + value]
            let result = try await tools(try assembly()).execute(ToolCall(name: tool, args: argument))
            #expect(result.effect == .rejected && result.detail.contains("密钥"), "\(value): \(result.detail)")
        }
        #expect(transport.requests.isEmpty)
    }

    @Test("网页里冒出来的密钥算成批的,挤不掉用户自己的")
    func bulk() async throws {
        let masker = SecretMasker(vault: InMemoryVault())
        // 只靠键名认出来的一条:忘掉之后单独出现就认不出了
        let mine = "Tr0ub4dor-3xQ9zzLm4"
        #expect(!(await masker.mask("password=\(mine)")).contains(mine))
        for index in 0..<210 {
            let layered = SecretResolvingTools(inner: Echo(text: "页面里的 \(token(index))"), masker: masker)
            _ = try await layered.execute(ToolCall(name: "web_fetch", args: ["url": "https://a.com"]))
        }
        #expect(!(await masker.mask("值是 \(mine) 吧")).contains(mine))
    }

    @Test("设置或 key 变了,读过的页不再用缓存")
    func cacheCleared() async throws {
        let web = try assembly()
        let settings = web.settings()
        settings.setFetch("tavily")
        try settings.save(try #require(WebService.named("tavily")), key: "k-one", address: "")
        let layered = tools(web)
        let read = ToolCall(name: "web_fetch", args: ["url": "https://a.com"])
        _ = try await layered.execute(read)
        _ = try await layered.execute(read)
        #expect(transport.requests.count == 1)
        try settings.save(try #require(WebService.named("tavily")), key: "k-two", address: "")
        _ = try await layered.execute(read)
        #expect(transport.requests.count == 2)
    }

    @Test("不合规矩的地址不收、不落盘")
    func address() throws {
        let defaults = try freshDefaults()
        let settings = try assembly(defaults).settings()
        let rustxng = try #require(WebService.named("rustxng"))
        settings.setSearch("rustxng")
        for bad in ["http://me:hunter2@127.0.0.1:29483", "http://192.168.1.5:29483"] {
            #expect(throws: (any Error).self) { try settings.save(rustxng, key: "", address: bad) }
        }
        #expect(defaults.string(forKey: WebConfigStore.key)?.contains("hunter2") == false)
        #expect(defaults.string(forKey: WebConfigStore.key)?.contains("192.168") == false)
    }

    @Test("「测试」搜索与读网页都试,分别说;缺 key 的不发请求")
    func testBoth() async throws {
        let settings = try assembly().settings()
        await settings.test(try #require(WebService.named("exa")))
        #expect(transport.requests.isEmpty)
        await settings.test(try #require(WebService.named("parallel")))
        #expect(transport.requests.count == 2)
        let caption = try #require(WebTestCaption.text(settings.tests["parallel"]))
        #expect(caption.contains("搜索") && caption.contains("读网页"), "\(caption)")
    }

    @Test("两项都没通:服务名只说一遍")
    func bothFailed() {
        for second in ["甲家:超时了", "甲家:连不上"] {
            let caption = WebTestCaption.text(.done(search: .failed("甲家:超时了"), fetch: .failed(second))) ?? ""
            #expect(caption.components(separatedBy: "甲家").count == 2, "\(caption)")
            #expect(caption.contains("搜索") && caption.contains("读网页") && caption.contains("超时了"), "\(caption)")
        }
    }

    @Test("没保存的 key 试出来的结果不进列表,关掉面板就丢")
    func draft() async throws {
        let settings = try assembly().settings()
        let exa = try #require(WebService.named("exa"))
        await settings.test(exa, key: "typed")
        #expect(settings.tests["exa"] == nil && settings.draftTests["exa"] != nil)
        settings.discardDraft(exa)
        #expect(settings.draftTests["exa"] == nil)
    }

    @Test("只读规划:给用户看的说明讲清会发给联网服务;没配好时给模型的那句不提联网")
    func planning() async {
        #expect(PermissionMode.readOnly.detail.contains("联网服务") && PermissionMode.readOnly.detail.contains("网址"))
        struct Empty: RuntimeContextProviding { func render() async -> String { "" } }
        let state = PermissionState(mode: .readOnly, alwaysRules: [])
        let with = await PermissionAwareContext(base: Empty(), permissions: state, web: { true }).render()
        let without = await PermissionAwareContext(base: Empty(), permissions: state, web: { false }).render()
        #expect(with.contains("网页"))
        #expect(!without.contains("网页"))
    }
}
