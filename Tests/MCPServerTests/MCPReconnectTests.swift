import AgentCore
import Foundation
import MCP
import Testing
@testable import MCPServer

/// 一次性的门:开之前 wait 的都挂着,开了之后(包括之后才来的)都直接过。不看钟
final class Latch: @unchecked Sendable {
    private let lock = NSLock()
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func open() {
        let waiting: [CheckedContinuation<Void, Never>] = lock.withLock {
            opened = true
            defer { waiters = [] }
            return waiters
        }
        waiting.forEach { $0.resume() }
    }

    func wait() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let go = lock.withLock { () -> Bool in
                if opened { return true }
                waiters.append(continuation)
                return false
            }
            if go { continuation.resume() }
        }
    }
}

/// 运行中重新加载(/reload):断开全部已开的 server,之后用到按新配置重新拉起(ADR-0018 第 5 条、ADR-0031)
@Suite("MCPServer:重新加载", .timeLimit(.minutes(1)))
struct MCPReconnectTests {
    private let lab = MCPServerConfig(name: "lab", transport: .stdio(command: "/bin/true", args: [], env: [:]), startupSeconds: 5)
    private let labChanged = MCPServerConfig(name: "lab", transport: .stdio(command: "/bin/false", args: [], env: [:]), startupSeconds: 5)

    private func tool(_ name: String) -> MCP.Tool {
        MCP.Tool(name: name, description: name,
                 inputSchema: ["type": "object", "properties": ["text": ["type": "string"]], "required": ["text"]])
    }

    private func text(_ value: String) -> Reply {
        (content: [.text(text: value, annotations: nil, _meta: nil)], isError: nil)
    }

    private func client(_ connector: FakeConnector) -> MCPClient {
        var options = MCPClient.Options()
        options.clock = ManualClock()
        options.callTimeout = .seconds(30)
        return MCPClient(options: options, connector: connector, onProblem: { _ in })
    }

    private func echo(_ tools: any ToolExecuting) async throws -> ToolResult {
        try await tools.execute(ToolCall(id: "", name: "mcp__lab__echo", arguments: .object(["text": .string("a")])))
    }

    @Test("重连:已开的断开并报个数;之后开工按新配置拉起新进程")
    func reconnectUsesNewConfig() async throws {
        let first = FakeConnection(tools: [tool("echo")]) { _ in self.text("旧") }
        let second = FakeConnection(tools: [tool("echo")]) { _ in self.text("新") }
        let connector = FakeConnector([.success(first), .success(second)])
        let client = client(connector)
        let config = ConfigBox(MCPConfig(servers: [lab]))
        let tools = client.tools(servers: ["lab"], config: { config.value })
        await tools.prepare()
        #expect(try await echo(tools).detail == "旧")

        config.value = MCPConfig(servers: [labChanged])
        let reconnection = await client.reconnectAll()
        #expect(reconnection.disconnected == 1)
        await reconnection.drained.value
        #expect(first.disconnectCount == 1)

        let fresh = client.tools(servers: ["lab"], config: { config.value })
        await fresh.prepare()
        #expect(connector.connectCount == 2)
        #expect(try await echo(fresh).detail == "新")
    }

    @Test("没开过的 server 不算断开;没开过任何 server 时重连是空操作")
    func nothingOpen() async {
        let connector = FakeConnector([])
        let reconnection = await client(connector).reconnectAll()
        #expect(reconnection.disconnected == 0)
        await reconnection.drained.value
        #expect(connector.connectCount == 0)
    }

    @Test("在途的调用:等它做完、把结果交回,再断开旧进程;不打断它")
    func inFlightCallFinishesFirst() async throws {
        let started = Latch()
        let release = Latch()
        let first = FakeConnection(tools: [tool("echo")]) { _ in
            started.open()
            await release.wait()
            return self.text("旧的做完了")
        }
        let connector = FakeConnector([.success(first)])
        let client = client(connector)
        let tools = client.tools(servers: ["lab"], config: { MCPConfig(servers: [self.lab]) })
        await tools.prepare()
        let call = Task { try await echo(tools) }
        await started.wait()

        let reconnection = await client.reconnectAll()
        #expect(reconnection.disconnected == 1)
        #expect(first.disconnectCount == 0)  // 调用还在途:旧进程先不断
        release.open()
        #expect(try await call.value.detail == "旧的做完了")
        await reconnection.drained.value
        #expect(first.disconnectCount == 1)
    }

    @Test("重连前开工、还在跑的任务:之后的调用按新配置现连上,不说「没挂上」")
    func runningTaskReconnectsOnNextCall() async throws {
        let first = FakeConnection(tools: [tool("echo")]) { _ in self.text("旧") }
        let second = FakeConnection(tools: [tool("echo")]) { _ in self.text("新") }
        let connector = FakeConnector([.success(first), .success(second)])
        let client = client(connector)
        let config = ConfigBox(MCPConfig(servers: [lab]))
        let tools = client.tools(servers: ["lab"], config: { config.value })
        await tools.prepare()
        config.value = MCPConfig(servers: [labChanged])
        await client.reconnectAll().drained.value

        #expect(try await echo(tools).detail == "新")
        #expect(connector.connectCount == 2)
    }

    @Test("重连之后 mcp.json 里没有这个 server 了:在跑的任务再调它,说清楚是配置里没有了")
    func removedServer() async throws {
        let first = FakeConnection(tools: [tool("echo")]) { _ in self.text("旧") }
        let client = client(FakeConnector([.success(first)]))
        let config = ConfigBox(MCPConfig(servers: [lab]))
        let tools = client.tools(servers: ["lab"], config: { config.value })
        await tools.prepare()
        config.value = .empty
        await client.reconnectAll().drained.value

        let result = try await echo(tools)
        #expect(!result.ok)
        #expect(result.detail.contains("mcp.json 里已经没有"))
    }
}
