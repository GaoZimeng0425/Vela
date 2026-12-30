import AgentCore
import Foundation
import MCP
import Testing
@testable import MCPServer

/// 钩子在客户端上的两个入口(ADR-0028 第 12 节):先连规则涉及的 server、按规则指定的时限调一次、把回包里的文字交回去
@Suite("MCPServer:钩子的调用", .timeLimit(.minutes(5)))
struct MCPHookCallTests {
    private typealias Reply = (content: [MCP.Tool.Content], isError: Bool?)

    private func server(_ name: String) -> MCPServerConfig {
        MCPServerConfig(name: name, transport: .stdio(command: "/bin/true", args: [], env: [:]), startupSeconds: 5)
    }

    private func text(_ value: String, error: Bool? = nil) -> Reply {
        (content: [.text(text: value, annotations: nil, _meta: nil)], isError: error)
    }

    private func client(_ connector: FakeConnector) -> (MCPClient, ProblemLog) {
        let log = ProblemLog()
        var options = MCPClient.Options()
        options.clock = ManualClock()
        return (MCPClient(options: options, connector: connector, onProblem: { log.add($0) }), log)
    }

    @Test("规则涉及的 server 先连一次,交回连上了的;配置里没有的报一次,不重复报")
    func connectsRuleServers() async {
        let (client, log) = client(FakeConnector([.success(FakeConnection(tools: []) { _ in self.text("好") })]))
        let config = MCPConfig(servers: [server("lab")])
        let connected = await client.connectForHooks(servers: ["lab", "ghost"], config: { config })
        #expect(connected == ["lab"])
        #expect(log.all.map(\.kind) == [.notConfigured])
        #expect(log.all.first?.server == "ghost")
        _ = await client.connectForHooks(servers: ["lab", "ghost"], config: { config })
        #expect(log.all.count == 1)
    }

    @Test("拉不起的 server 不算连上的,也不在这里重报(没启动好由会话层报)")
    func failedStartIsNotConnected() async {
        let (client, log) = client(FakeConnector([.failure(MCPClientError.launchFailed("不行"))]))
        let config = MCPConfig(servers: [server("lab")])
        let connected = await client.connectForHooks(servers: ["lab"], config: { config })
        #expect(connected.isEmpty)
        #expect(log.all.map(\.kind) == [.failedToStart])
    }

    @Test("调一次:参数从 JSON 值转过去,回包的文字交回来")
    func callsTheTool() async throws {
        let connection = FakeConnection(tools: []) { _ in self.text("{\"block\": \"不许删\"}") }
        let (client, _) = client(FakeConnector([.success(connection)]))
        let config = MCPConfig(servers: [server("lab")])
        let arguments = JSONValue.object(["tool": .string("click"), "step": .number(3), "nested": .object(["a": .bool(true)])])
        let reply = try await client.callHook(server: "lab", tool: "check_action", arguments: arguments, within: .seconds(60),
                                              config: { config })
        #expect(reply == MCPHookReply(text: "{\"block\": \"不许删\"}", problem: nil))
        #expect(connection.received.count == 1)
        let call = connection.received[0]
        #expect(call.name == "check_action")
        #expect(call.arguments["tool"] == .string("click"))
        #expect(call.arguments["step"] == .int(3))
        #expect(call.arguments["nested"] == .object(["a": .bool(true)]))
    }

    @Test("没先连也能调:现连一次")
    func connectsOnDemand() async throws {
        let (client, _) = client(FakeConnector([.success(FakeConnection(tools: []) { _ in self.text("好") })]))
        let config = MCPConfig(servers: [server("lab")])
        let reply = try await client.callHook(server: "lab", tool: "check", arguments: .object([:]), within: .seconds(60),
                                              config: { config })
        #expect(reply.text == "好")
    }

    @Test("server 回的是错:交回原因,不抛;配置里没有这个 server、参数不是对象同理")
    func failuresAreProblems() async throws {
        let (client, _) = client(FakeConnector([.success(FakeConnection(tools: []) { _ in self.text("参数不对", error: true) })]))
        let config = MCPConfig(servers: [server("lab")])
        let errored = try await client.callHook(server: "lab", tool: "check", arguments: .object([:]), within: .seconds(60),
                                                config: { config })
        #expect(errored == MCPHookReply(text: nil, problem: "参数不对"))
        let missing = try await client.callHook(server: "ghost", tool: "check", arguments: .object([:]), within: .seconds(60),
                                                config: { config })
        #expect(missing.problem == "mcp.json 里没有「ghost」这个 server")
        let notObject = try await client.callHook(server: "lab", tool: "check", arguments: .array([]), within: .seconds(60),
                                                  config: { config })
        #expect(notObject.problem == "钩子的参数不是一个对象")
    }

    @Test("到点没回话:按失败交回,连接不断开,之后同一连接上的调用照常")
    func timesOut() async throws {
        let slow = FakeConnection(tools: []) { name in
            // 第二次起不卡:验连接还在
            if name == "stall" { try await Task.sleep(for: .seconds(3600)) }
            return self.text("晚了")
        }
        let (client, _) = client(FakeConnector([.success(slow)]))
        let config = MCPConfig(servers: [server("lab")])
        let stalled = try await client.callHook(server: "lab", tool: "stall", arguments: .object([:]), within: .milliseconds(200),
                                                config: { config })
        #expect(stalled == MCPHookReply(text: nil, problem: "等了 不到 1 秒 没回话"))
        #expect(slow.disconnectCount == 0)
        let quick = try await client.callHook(server: "lab", tool: "quick", arguments: .object([:]), within: .seconds(60),
                                              config: { config })
        #expect(quick.text == "晚了")
    }

    @Test("被停止:抛取消,不当失败")
    func cancelPassesThrough() async throws {
        let (client, _) = client(FakeConnector([.success(FakeConnection(tools: []) { _ in
            try await Task.sleep(for: .seconds(3600))
            return self.text("晚了")
        })]))
        let config = MCPConfig(servers: [server("lab")])
        let call = Task { try await client.callHook(server: "lab", tool: "stall", arguments: .object([:]), within: .seconds(60),
                                                    config: { config }) }
        call.cancel()
        await #expect(throws: CancellationError.self) { try await call.value }
    }

    @Test("开工前就已经被停止:连都不连,照样抛取消,不当「没连上」")
    func cancelledBeforeItStarts() async throws {
        let connection = FakeConnection(tools: []) { _ in self.text("晚了") }
        let (client, _) = client(FakeConnector([.success(connection)]))
        let config = MCPConfig(servers: [server("lab")])
        let call = Task {
            withUnsafeCurrentTask { $0?.cancel() } // 一开工就已经被停止
            return try await client.callHook(server: "lab", tool: "check", arguments: .object([:]), within: .seconds(60),
                                             config: { config })
        }
        await #expect(throws: CancellationError.self) { try await call.value }
        #expect(connection.received.isEmpty)
    }
}
