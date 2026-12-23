import AgentCore
import Foundation
import Session
import TestTempRoot
@testable import MCP
@testable import MCPServer
@testable import Vela

/// 一套接好的 MCP 接线:真的客户端与 SDK、真的 mcp.json、内存里的钥匙串、假的 server 与浏览器
struct MCPLoginRig {
    /// 几路并发来写的一份清单
    final class Lines: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [String] = []
        func add(_ text: String) { lock.withLock { entries.append(text) } }
        var all: [String] { lock.withLock { entries } }
    }

    private struct NoTools: ToolExecuting {
        let specs: [ToolSpec] = []
        func execute(_ call: ToolCall) async throws -> ToolResult { .failure("未知工具:\(call.name)") }
    }

    let world: LoginWorld
    let browser: FakeBrowser
    let keychain = MemoryKeychain()
    /// 给用户看的提示
    let notices = Lines()
    /// 给 agent 的事实;DebugLog 写的就是这里的 message
    let facts = Lines()
    /// 告诉过「盯着它」的值
    let watched = Lines()
    let directory: URL
    let mounting: MCPMounting

    var file: URL { directory.appendingPathComponent("mcp.json") }

    init(world: LoginWorld, browser: FakeBrowser = FakeBrowser(), headers: [String: String] = [:],
         loginTimeout: Duration = .seconds(30), clock: any SessionClock = ContinuousClock()) throws {
        self.world = world
        self.browser = browser
        directory = TestTempRoot.url.appendingPathComponent("vela-mcp-login-\(UUID().uuidString)")
        try Self.write(url: world.url, headers: headers, to: directory.appendingPathComponent("mcp.json"))
        mounting = MCPMounting(
            configURL: directory.appendingPathComponent("mcp.json"),
            secrets: ConfigSecrets(store: keychain, onValue: { [watched] in watched.add($0) }),
            openLoginPage: { await browser.open($0) },
            tuning: { options in
                options.callTimeout = .seconds(10)
                options.loginTimeout = loginTimeout
                options.clock = clock
                // 假的授权服务是本机的 http;SDK 只在自己包里开了这个口子
                options.tuneOAuth = { configuration in
                    var configuration = configuration
                    configuration.allowLoopbackHTTPAuthorizationServerEndpoints = true
                    return configuration
                }
            }, notice: { [notices] in notices.add($0) }
        )
        mounting.onAgentProblem = { [facts] in facts.add("\($0.kind.rawValue)|\($0.message)|\($0.agentNotice)") }
    }

    private static func write(url: String, headers: [String: String], to file: URL) throws {
        var server: [String: Any] = ["name": "lab", "url": url, "startupSeconds": 10]
        if !headers.isEmpty { server["headers"] = headers }
        try RegularFile.write(try JSONSerialization.data(withJSONObject: ["servers": [server]], options: .sortedKeys), to: file)
    }

    /// 手改 mcp.json 里的地址
    func moveServer(to url: String) throws { try Self.write(url: url, headers: [:], to: file) }

    /// 一件挂了这个 server 的 agent 的工具目录,开工过了
    func agentTools() async -> any ToolExecuting {
        let profile = AgentProfile(id: "tester", summary: "测试用", systemPrompt: "你是测试", mcpServers: ["lab"])
        let tools = mounting.tools(for: profile, local: NoTools())
        await tools.prepare()
        return tools
    }

    func echo(_ tools: any ToolExecuting) async throws -> ToolResult {
        try await tools.execute(ToolCall(id: "", name: "mcp__lab__echo", arguments: .object([:])))
    }

    func state() async -> MCPLoginState? { await mounting.loginStates()["lab"] }

    func close() async {
        await mounting.client.shutdown()
        world.stop()
        try? FileManager.default.removeItem(at: directory)
    }
}
