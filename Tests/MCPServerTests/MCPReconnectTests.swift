import AgentCore
import Foundation
import MCP
import Testing
import TestWaits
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

    /// 等门开:开着立即过。最多等一段(实现退化、门一直不开时到点记一条失败并返回,失败落在调用处,不再挂住)
    func wait(sourceLocation: SourceLocation = #_sourceLocation) async {
        _ = await TestWaits.bounded(sourceLocation: sourceLocation) { await self.unboundedWait() }
    }

    /// 同 `wait`,但不理会取消、不记失败:连接器在「会被测试主动取消的任务里」演卡住的握手,
    /// 解围靠它自己的取消处理器开门——若这里也走有界版,测试的取消会被当成一条失败记下来
    func waitIgnoringCancellation() async {
        await unboundedWait()
    }

    private func unboundedWait() async {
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

/// 按剧本建连接;编号在 `gated` 里的那几次 connect 进门先报到(entered),再等 gate 开(不理会取消,模拟卡住的握手)
final class GatedConnector: MCPConnecting, @unchecked Sendable {
    private let lock = NSLock()
    private var script: [FakeConnection]
    private var connects = 0
    private let gated: Set<Int>
    let entered = Latch()
    let gate = Latch()

    init(_ script: [FakeConnection], gated: Set<Int> = [1]) {
        self.script = script
        self.gated = gated
    }

    func connect(_ server: MCPServerConfig, timeout: Duration,
                 onClosed: @escaping @Sendable () -> Void) async throws -> any MCPConnection {
        let (n, next): (Int, FakeConnection?) = lock.withLock {
            connects += 1
            return (connects, script.isEmpty ? nil : script.removeFirst())
        }
        if gated.contains(n) {
            entered.open()
            await gate.waitIgnoringCancellation()
        }
        guard let next else { throw MCPClientError.launchFailed("剧本用完了") }
        next.onClose(onClosed)
        return next
    }

    var connectCount: Int { lock.withLock { connects } }
}

/// 握手卡住、理会取消的连接器:编号在 `gated` 里的 connect 进门先报到(entered),等 gate 开或被取消;被取消时报 cancelled
final class CancellableConnector: MCPConnecting, @unchecked Sendable {
    private let lock = NSLock()
    private var script: [FakeConnection]
    private var connects = 0
    private let gated: Set<Int>
    let entered = Latch()
    let gate = Latch()
    let cancelled = Latch()

    init(_ script: [FakeConnection], gated: Set<Int> = [1]) {
        self.script = script
        self.gated = gated
    }

    func connect(_ server: MCPServerConfig, timeout: Duration,
                 onClosed: @escaping @Sendable () -> Void) async throws -> any MCPConnection {
        let (n, next): (Int, FakeConnection?) = lock.withLock {
            connects += 1
            return (connects, script.isEmpty ? nil : script.removeFirst())
        }
        if gated.contains(n) {
            entered.open()
            await withTaskCancellationHandler { await gate.waitIgnoringCancellation() } onCancel: {
                cancelled.open()
                gate.open()
            }
            try Task.checkCancellation()
        }
        guard let next else { throw MCPClientError.launchFailed("剧本用完了") }
        next.onClose(onClosed)
        return next
    }

    var connectCount: Int { lock.withLock { connects } }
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
        _ = await TestWaits.finished(reconnection.drained)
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
        _ = await TestWaits.finished(reconnection.drained)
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
        #expect(try await TestWaits.result(call).detail == "旧的做完了")
        _ = await TestWaits.finished(reconnection.drained)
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
        _ = await TestWaits.finished(await client.reconnectAll().drained)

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
        _ = await TestWaits.finished(await client.reconnectAll().drained)

        let result = try await echo(tools)
        #expect(!result.ok)
        #expect(result.detail.contains("mcp.json 里已经没有"))
    }

    private func gatedClient(_ connector: GatedConnector) -> MCPClient {
        var options = MCPClient.Options()
        options.clock = ManualClock()
        options.callTimeout = .seconds(30)
        return MCPClient(options: options, connector: connector, onProblem: { _ in })
    }

    @Test("连到一半会话被收掉:连上的那条当场断开,不留没人管的进程;开工拿到的是空目录")
    func retiredWhileConnecting() async throws {
        let connection = FakeConnection(tools: [tool("echo")]) { _ in self.text("好") }
        let connector = GatedConnector([connection])
        let client = gatedClient(connector)
        let tools = client.tools(servers: ["lab"], config: { MCPConfig(servers: [self.lab]) })
        let preparing = Task { await tools.prepare() }
        await connector.entered.wait()

        let reconnection = await client.reconnectAll()
        #expect(reconnection.disconnected == 0)  // 还没连上,不算断开
        connector.gate.open()
        _ = await TestWaits.finished(preparing)
        _ = await TestWaits.finished(reconnection.drained)
        #expect(connection.disconnectCount == 1)
        #expect(tools.specs.isEmpty)
    }

    @Test("两件任务同时开工挂同一个 server:只连一次,两边都拿到工具")
    func concurrentPrepareConnectsOnce() async throws {
        let connector = GatedConnector([FakeConnection(tools: [tool("echo")]) { _ in self.text("好") }])
        let client = gatedClient(connector)
        let first = client.tools(servers: ["lab"], config: { MCPConfig(servers: [self.lab]) })
        let second = client.tools(servers: ["lab"], config: { MCPConfig(servers: [self.lab]) })
        let a = Task { await first.prepare() }
        await connector.entered.wait()
        let b = Task { await second.prepare() }
        connector.gate.open()
        _ = await TestWaits.finished(a)
        _ = await TestWaits.finished(b)
        #expect(connector.connectCount == 1)
        #expect(first.specs.map(\.name) == ["mcp__lab__echo"])
        #expect(second.specs.map(\.name) == ["mcp__lab__echo"])
    }

    @Test("重新加载后在跑的任务两次调用同时到:只现连一次,两次都按新连接做,不报「没连上」")
    func concurrentFirstCalls() async throws {
        let old = FakeConnection(tools: [tool("echo")]) { _ in self.text("旧") }
        let fresh = FakeConnection(tools: [tool("echo")]) { _ in self.text("新") }
        let connector = GatedConnector([old, fresh], gated: [2])
        let client = gatedClient(connector)
        let tools = client.tools(servers: ["lab"], config: { MCPConfig(servers: [self.lab]) })
        await tools.prepare()
        _ = await TestWaits.finished(await client.reconnectAll().drained)

        let a = Task { try await echo(tools) }
        await connector.entered.wait()
        let b = Task { try await echo(tools) }
        connector.gate.open()
        #expect(try await TestWaits.result(a).detail == "新")
        #expect(try await TestWaits.result(b).detail == "新")
        #expect(connector.connectCount == 2)
    }

    private func cancellableClient(_ connector: CancellableConnector) -> MCPClient {
        var options = MCPClient.Options()
        options.clock = ManualClock()
        return MCPClient(options: options, connector: connector, onProblem: { _ in })
    }

    @Test("等连接的人都被停止:取消那次连接并放下;之后开工另起一次,照常连上")
    func allWaitersCancelled() async throws {
        let connector = CancellableConnector([FakeConnection(tools: [tool("echo")]) { _ in self.text("好") },
                                              FakeConnection(tools: [tool("echo")]) { _ in self.text("好") }])
        let client = cancellableClient(connector)
        let first = client.tools(servers: ["lab"], config: { MCPConfig(servers: [self.lab]) })
        let second = client.tools(servers: ["lab"], config: { MCPConfig(servers: [self.lab]) })
        let a = Task { await first.prepare() }
        await connector.entered.wait()
        let b = Task { await second.prepare() }
        // 实现退化、没人再等连接时到点记一条失败,不再挂住
        _ = await TestWaits.bounded { await client.sessions["lab"]?.waitUntilWaiting(2) }
        a.cancel()
        b.cancel()
        await connector.cancelled.wait()
        _ = await TestWaits.finished(a)
        _ = await TestWaits.finished(b)
        #expect(first.specs.isEmpty && second.specs.isEmpty)

        let later = client.tools(servers: ["lab"], config: { MCPConfig(servers: [self.lab]) })
        await later.prepare()
        #expect(connector.connectCount == 2)
        #expect(later.specs.map(\.name) == ["mcp__lab__echo"])
    }

    @Test("等连接的人只停了一个:连接照常做完,没停的那个拿到工具")
    func oneWaiterCancelled() async throws {
        let connector = CancellableConnector([FakeConnection(tools: [tool("echo")]) { _ in self.text("好") }])
        let client = cancellableClient(connector)
        let first = client.tools(servers: ["lab"], config: { MCPConfig(servers: [self.lab]) })
        let second = client.tools(servers: ["lab"], config: { MCPConfig(servers: [self.lab]) })
        let a = Task { await first.prepare() }
        await connector.entered.wait()
        let b = Task { await second.prepare() }
        _ = await TestWaits.bounded { await client.sessions["lab"]?.waitUntilWaiting(2) }
        a.cancel()
        _ = await TestWaits.finished(a)
        connector.gate.open()
        _ = await TestWaits.finished(b)
        #expect(second.specs.map(\.name) == ["mcp__lab__echo"])
        #expect(connector.connectCount == 1)
    }
}
