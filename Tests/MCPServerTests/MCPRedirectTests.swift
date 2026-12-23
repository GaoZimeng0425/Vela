import AgentCore
import Foundation
import MCP
import Testing
import TestWaits
@testable import MCPServer

/// 远程 server 回重定向(ADR-0018「实施记录:远程 server 的重定向」):一律不跟,配置里的请求头不出它写明的那个地址。
/// 两个来源是本机回环上的两个端口:A 是配置里写的,B 是 A 要把请求转过去的
@Suite("MCPServer:远程重定向", .timeLimit(.minutes(2)))
struct MCPRedirectTests {
    typealias Step = LoopbackMCPServer.Step
    static let statuses = [301, 302, 303, 307, 308]
    private static let token = "fake-token-0001"

    /// 配好令牌的客户端,挂着 A
    private struct Run {
        let client: MCPClient
        let tools: any ToolExecuting
        let log = ProblemLog()

        init(_ server: LoopbackMCPServer) throws {
            let url = try #require(URL(string: server.origin + "/mcp"))
            let config = MCPConfig(servers: [MCPServerConfig(
                name: "lab", transport: .http(url: url, headers: ["Authorization": "Bearer \(token)", "X-Api-Key": token]), startupSeconds: 5
            )])
            var options = MCPClient.Options()
            options.callTimeout = .seconds(10)
            client = MCPClient(options: options, onProblem: { [log] in log.add($0) })
            tools = client.tools(servers: ["lab"], config: { config })
        }

        func echo() async throws -> ToolResult {
            try await tools.execute(ToolCall(id: "", name: "mcp__lab__echo", arguments: .object([:])))
        }
    }

    /// A 在 step 这一步把请求转到 B;转去的地址里也带着令牌,看它会不会被抄进报错
    private func redirecting(_ step: Step, _ status: Int) async throws -> (origin: LoopbackMCPServer, target: LoopbackMCPServer) {
        let target = try await LoopbackMCPServer.start()
        let location = "\(target.origin)/elsewhere/\(Self.token)?key=\(Self.token)"
        return (try await LoopbackMCPServer.start(redirect: .init(step: step, status: status, location: location)), target)
    }

    @Test("对照:SDK 的传输不加守卫时会跟过去——B 收到自定义的令牌头,307 / 308 连正文一起;Authorization 由系统摘掉",
          arguments: Step.allCases, statuses)
    func unguardedTransportLeaks(step: Step, status: Int) async throws {
        let (origin, target) = try await redirecting(step, status)
        defer { origin.stop(); target.stop() }
        let transport = HTTPClientTransport(endpoint: try #require(URL(string: origin.origin + "/mcp")), requestModifier: { request in
            var request = request
            request.setValue("Bearer \(Self.token)", forHTTPHeaderField: "Authorization")
            request.setValue(Self.token, forHTTPHeaderField: "X-Api-Key")
            return request
        })
        let client = Client(name: "unguarded", version: "1")
        let use = Task {
            _ = try await client.connect(transport: transport)
            if step == .call { _ = try await client.callTool(name: "echo") }
        }
        #expect(await TestWaits.until(within: .seconds(15)) { !target.requests.isEmpty })
        use.cancel()
        await client.disconnect()

        let sent = try #require(origin.requests(step).first)
        #expect(sent.headers["authorization"] == "Bearer \(Self.token)")
        let leaked = try #require(target.requests.first)
        #expect(leaked.headers["x-api-key"] == Self.token)
        #expect(leaked.headers["authorization"] == nil)
        // 301 / 302 / 303 改成不带正文的 GET;307 / 308 方法与正文照旧(长连接流本来就是 GET)
        #expect(leaked.step == (status >= 307 ? step : .stream))
    }

    @Test("握手的 POST 被重定向:B 一个请求也收不到;报没启动好,说清是重定向、指到哪,不带令牌", arguments: statuses)
    func handshakeRefused(status: Int) async throws {
        let (origin, target) = try await redirecting(.handshake, status)
        defer { origin.stop(); target.stop() }
        let run = try Run(origin)
        await run.tools.prepare()

        #expect(run.tools.specs.isEmpty)
        await run.log.wait(1)
        let problem = try #require(run.log.all.first)
        #expect(problem.kind == .failedToStart)
        #expect(problem.message.contains("重定向(HTTP \(status))"))
        #expect(problem.message.contains(target.origin))
        #expect(!problem.message.contains(Self.token))
        #expect(origin.requests.map(\.step) == [.handshake])
        #expect(target.requests.count == 0)
        await run.client.shutdown()
    }

    @Test("调工具的 POST 被重定向:B 一个请求也收不到;按失败回喂,说清是重定向、指到哪,不带令牌", arguments: statuses)
    func callRefused(status: Int) async throws {
        let (origin, target) = try await redirecting(.call, status)
        defer { origin.stop(); target.stop() }
        let run = try Run(origin)
        await run.tools.prepare()
        #expect(run.tools.specs.map(\.name) == ["mcp__lab__echo"])

        let reply = try await run.echo()
        #expect(!reply.ok)
        #expect(reply.detail.contains("重定向(HTTP \(status))"))
        #expect(reply.detail.contains(target.origin))
        #expect(!reply.detail.contains(Self.token))
        #expect(origin.requests(.call).count == 1)
        #expect(target.requests.count == 0)
        await run.client.shutdown()
    }

    @Test("长连接的 GET 被重定向:B 一个请求也收不到,工具照常能调", arguments: statuses)
    func streamRefused(status: Int) async throws {
        let (origin, target) = try await redirecting(.stream, status)
        defer { origin.stop(); target.stop() }
        let run = try Run(origin)
        await run.tools.prepare()
        // SDK 的长连接断了隔 3 秒重连:第二个 GET 到了,说明第一个已经收场,B 该收到早收到了
        #expect(await TestWaits.until(within: .seconds(20)) { origin.requests(.stream).count >= 2 })

        #expect(try await run.echo().ok)
        #expect(target.requests.count == 0)
        #expect(run.log.all.isEmpty)
        await run.client.shutdown()
    }

    @Test("同一主机换路径的重定向也不跟,报错里说明是同一主机", arguments: [Step.handshake, .call])
    func samePlaceRefused(step: Step) async throws {
        let origin = try await LoopbackMCPServer.start(redirect: .init(step: step, status: 307, location: "/moved/\(Self.token)"))
        defer { origin.stop() }
        let run = try Run(origin)
        await run.tools.prepare()
        let said = step == .call ? try await run.echo().detail : run.log.all.first?.message ?? ""

        #expect(said.contains("重定向(HTTP 307)"))
        #expect(said.contains("同一主机 \(origin.origin)"))
        #expect(!said.contains(Self.token))
        #expect(origin.requests(step).count == 1)
        #expect(Set(origin.requests.map(\.path)) == ["/mcp"])
        await run.client.shutdown()
    }

    @Test("不回重定向的照常:能连、能列、能调,回包走 JSON、事件流、长连接流都收得到;三步都带着令牌",
          arguments: [LoopbackMCPServer.CallRoute.json, .postStream, .getStream])
    func worksWithoutRedirect(route: LoopbackMCPServer.CallRoute) async throws {
        let server = try await LoopbackMCPServer.start(route: route)
        defer { server.stop() }
        let run = try Run(server)
        await run.tools.prepare()
        #expect(run.tools.specs.map(\.name) == ["mcp__lab__echo"])
        #expect(await TestWaits.until(within: .seconds(15)) { server.requests(.stream).count == 1 })

        #expect(try await run.echo() == ToolResult(ok: true, detail: "echo 回话"))
        for step in Step.allCases {
            let sent = try #require(server.requests(step).first)
            #expect(sent.headers["authorization"] == "Bearer \(Self.token)")
            #expect(sent.headers["x-api-key"] == Self.token)
        }
        #expect(run.log.all.isEmpty)
        await run.client.shutdown()
        // 断开要真的断到 server 那头:代发请求的会话是共用的,不会随连接一起作废
        #expect(await TestWaits.until { server.openStreams == 0 })
    }

    private static let challenges = [
        #"Basic realm="lab""#, #"Digest realm="lab", nonce="fake-nonce", qop="auth""#, #"Bearer resource_metadata="http://127.0.0.1/meta""#,
    ]

    @Test("server 回 401(Basic / Digest / Bearer 质询):握手立刻报要认证,不拖到时限", arguments: challenges)
    func handshakeUnauthorized(scheme: String) async throws {
        let server = try await LoopbackMCPServer.start(challenge: .init(step: .handshake, scheme: scheme))
        defer { server.stop() }
        let run = try Run(server)
        await run.tools.prepare()

        await run.log.wait(1)
        let problem = try #require(run.log.all.first)
        #expect(problem.kind == .failedToStart)
        #expect(problem.message.contains("Authentication required"))
        await run.client.shutdown()
    }

    @Test("server 回 401(Basic / Digest / Bearer 质询):调工具按确定失败回喂,不当成超时、也不说可能已经执行了", arguments: challenges)
    func callUnauthorized(scheme: String) async throws {
        let server = try await LoopbackMCPServer.start(challenge: .init(step: .call, scheme: scheme))
        defer { server.stop() }
        let run = try Run(server)
        await run.tools.prepare()

        let reply = try await run.echo()
        #expect(!reply.ok)
        #expect(reply.effect == nil)
        #expect(reply.detail.contains("Authentication required"))
        #expect(run.log.all.isEmpty)
        await run.client.shutdown()
    }

    @Test("调用途中连接断了:照旧按「可能已经执行了」回喂,不当成确定没做")
    func cutCallStaysUncertain() async throws {
        let server = try await LoopbackMCPServer.start(route: .cut)
        defer { server.stop() }
        let run = try Run(server)
        await run.tools.prepare()

        let reply = try await run.echo()
        #expect(reply.effect == .uncertain)
        #expect(reply.detail.contains("不要盲目重试"))
        await run.client.shutdown()
    }

    @Test("SDK 的 OAuth 登录借同一份配置时:重定向也不跟,3xx 原样交回去,授权码取得到")
    func oauthCodeStillReadable() async throws {
        let target = try await LoopbackMCPServer.start()
        let callback = try #require(URL(string: target.origin + "/callback"))
        let location = "\(callback.absoluteString)?code=fake-code&state=fake-state"
        let origin = try await LoopbackMCPServer.start(redirect: .init(step: .stream, status: 302, location: location))
        defer { origin.stop(); target.stop() }
        let configuration = URLSessionConfiguration.default
        RedirectRefusingProtocol.install(in: configuration)

        let code = try await OAuthAuthorizationCodeFlow().perform(
            authorizationURL: try #require(URL(string: origin.origin + "/authorize")), redirectURI: callback, state: "fake-state",
            delegate: nil, session: URLSession(configuration: configuration)
        )
        #expect(code == "fake-code")
        #expect(origin.requests.count == 1)
        #expect(target.requests.count == 0)
    }

    @Test("同一主机上挂 8 个 server:长连接各占一条,调工具不用等它们腾位置")
    func manyServersOnOneHost() async throws {
        let server = try await LoopbackMCPServer.start()
        defer { server.stop() }
        let runs = try (0..<8).map { _ in try Run(server) }
        for run in runs { await run.tools.prepare() }
        #expect(await TestWaits.until(within: .seconds(15)) { server.requests(.stream).count == 8 })

        let call = Task { try await runs[7].echo() }
        #expect(try await TestWaits.result(call).ok)
        for run in runs { await run.client.shutdown() }
    }
}
