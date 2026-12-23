import AgentCore
import Foundation
import Testing
@testable import MCPServer

/// 点了名才给的变量(模型 key 走这条路,ADR-0040)从客户端的选项一路带到 server:本地进程的环境、远程的请求头各验一遍。
/// 中间哪一步漏了转交,写了 `${变量}` 的 server 都会报「环境变量没定义」起不来
@Suite("MCPServer:点了名才给的变量", .serialized, .timeLimit(.minutes(1)))
struct MCPNamedVariablesTests {
    private func echo(from transport: MCPServerConfig.Transport) async throws -> String {
        var options = MCPClient.Options()
        options.environment = { ["HOME": NSTemporaryDirectory()] }
        options.namedVariables = ["LAB_KEY": "named-42"]
        options.resolveExecutable = { command, _ in command }
        options.searchPath = { _ in "/usr/bin:/bin" }
        let log = ProblemLog()
        let client = MCPClient(options: options, onProblem: { log.add($0) })
        let config = MCPConfig(servers: [MCPServerConfig(name: "lab", transport: transport, startupSeconds: 10)])
        let tools = client.tools(servers: ["lab"], config: { config })
        await tools.prepare()
        let reply = try? await tools.execute(ToolCall(id: "", name: "mcp__lab__echo", arguments: .object(["text": .string("在")])))
        await client.shutdown()
        #expect(log.all.isEmpty)
        return reply?.detail ?? ""
    }

    @Test("本地 server 的 env 里写了 ${变量}:进程环境里拿得到")
    func reachesLocalServer() async throws {
        let reply = try await echo(from: .stdio(command: LabFixture.locate(), args: [], env: ["LAB_TOKEN": "${LAB_KEY}"]))
        #expect(reply.contains(#""token":"named-42""#))
    }

    @Test("远程 server 的请求头里写了 ${变量}:请求带得到")
    func reachesRemoteServer() async throws {
        let pidFile = FileManager.default.temporaryDirectory.appending(path: "vela-mcp-named-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: pidFile) }
        let server = try await LabHTTPServer.start(executable: LabFixture.locate(), pidFile: pidFile.path)
        let url = try #require(URL(string: "http://127.0.0.1:\(server.port)/mcp"))
        let reply = try? await echo(from: .http(url: url, headers: ["Authorization": "Bearer ${LAB_KEY}"]))
        await server.stop()
        #expect(reply?.contains(#""authorization":"Bearer named-42""#) == true)
    }
}
