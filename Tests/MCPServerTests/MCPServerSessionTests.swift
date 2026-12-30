import AgentCore
import Foundation
import MCP
import Synchronization
import Testing
import TestWaits
@testable import MCPServer

/// 手拨的钟:退避、空闲的判定不看墙钟
final class ManualClock: SessionClock, @unchecked Sendable {
    private let lock = NSLock()
    private var instant = ContinuousClock.now
    var now: ContinuousClock.Instant { lock.withLock { instant } }
    func advance(_ duration: Duration) { lock.withLock { instant = instant.advanced(by: duration) } }
}

/// 假连接:记下调用,按给的方式回话;可以演「对端没了」
final class FakeConnection: MCPConnection, @unchecked Sendable {
    private let lock = NSLock()
    private var calls: [(name: String, arguments: [String: MCP.Value])] = []
    private var disconnects = 0
    private var closedHandler: (@Sendable () -> Void)?
    private var peerGone = false
    let tools: [MCP.Tool]
    var stderr: [String] = []
    private let reply: @Sendable (String) async throws -> (content: [MCP.Tool.Content], isError: Bool?)

    init(tools: [MCP.Tool],
         reply: @escaping @Sendable (String) async throws -> (content: [MCP.Tool.Content], isError: Bool?)) {
        self.tools = tools
        self.reply = reply
    }

    func listTools() async throws -> [MCP.Tool] { tools }

    func callTool(name: String, arguments: [String: MCP.Value]) async throws -> (content: [MCP.Tool.Content], isError: Bool?) {
        lock.withLock { calls.append((name, arguments)) }
        return try await reply(name)
    }

    func disconnect() async { lock.withLock { disconnects += 1 } }

    /// 对端没了(进程退出)
    func closeFromServer() {
        let handler: (@Sendable () -> Void)? = lock.withLock {
            peerGone = true
            return closedHandler
        }
        handler?()
    }

    func onClose(_ handler: @escaping @Sendable () -> Void) { lock.withLock { closedHandler = handler } }

    var received: [(name: String, arguments: [String: MCP.Value])] { lock.withLock { calls } }
    var disconnectCount: Int { lock.withLock { disconnects } }
    var stderrTail: [String] { stderr }
    var isPeerGone: Bool { lock.withLock { peerGone } }
}

/// 假连接器:按剧本一次次建连接
final class FakeConnector: MCPConnecting, @unchecked Sendable {
    private let lock = NSLock()
    private var script: [Result<FakeConnection, Error>]
    private var connects = 0

    init(_ script: [Result<FakeConnection, Error>]) {
        self.script = script
    }

    func connect(_ server: MCPServerConfig, timeout: Duration,
                 onClosed: @escaping @Sendable () -> Void) async throws -> any MCPConnection {
        let next: Result<FakeConnection, Error> = lock.withLock {
            connects += 1
            return script.isEmpty ? .failure(MCPClientError.launchFailed("剧本用完了")) : script.removeFirst()
        }
        switch next {
        case .success(let connection):
            connection.onClose(onClosed)
            return connection
        case .failure(let error):
            throw error
        }
    }

    var connectCount: Int { lock.withLock { connects } }
}

/// 握手要等一会的连接器(测「开工时任务被停止」):每次 connect 先睡 `delay` 再回剧本里的下一条
final class StallingConnector: MCPConnecting, @unchecked Sendable {
    private let lock = NSLock()
    private var script: [FakeConnection]
    private var connects = 0
    var delay: Duration = .seconds(30)

    init(_ script: [FakeConnection]) {
        self.script = script
    }

    func connect(_ server: MCPServerConfig, timeout: Duration,
                 onClosed: @escaping @Sendable () -> Void) async throws -> any MCPConnection {
        let next: FakeConnection? = lock.withLock {
            connects += 1
            return script.isEmpty ? nil : script.removeFirst()
        }
        try await Task.sleep(for: delay)
        guard let next else { throw MCPClientError.launchFailed("剧本用完了") }
        next.onClose(onClosed)
        return next
    }

    /// 已经走进 connect 的次数(测试据此等 prepare 真正卡进握手,不按时长睡)
    var startedCount: Int { lock.withLock { connects } }
}

/// 报上来的问题(有的来自别的任务:进程退出的回调)
final class ProblemLog: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [MCPProblem] = []
    func add(_ problem: MCPProblem) { lock.withLock { entries.append(problem) } }
    var all: [MCPProblem] { lock.withLock { entries } }
    /// 等报上来的问题攒够 `count` 条:实现退化、一直不来时到点记一条失败(记在调用处),不再空转
    func wait(_ count: Int, sourceLocation: SourceLocation = #_sourceLocation) async {
        _ = await TestWaits.until(sourceLocation: sourceLocation) { self.all.count >= count }
    }
}

typealias Reply = (content: [MCP.Tool.Content], isError: Bool?)

/// 测试里可以换的一份配置(闭包要在并发代码里读)
final class ConfigBox: @unchecked Sendable {
    var value: MCPConfig
    init(_ value: MCPConfig) { self.value = value }
}

/// 客户端的会话(ADR-0018 第 2、5 条):用假连接器看它什么时候连、什么时候退避、什么时候断、报什么。
@Suite("MCPServer:会话", .timeLimit(.minutes(5)))
struct MCPServerSessionTests {
    private let lab = MCPServerConfig(name: "lab", transport: .stdio(command: "/bin/true", args: [], env: [:]), startupSeconds: 5)

    private func tool(_ name: String, extra: [String: MCP.Value] = [:]) -> MCP.Tool {
        var properties: [String: MCP.Value] = ["text": ["type": "string", "description": "要说的话"]]
        properties.merge(extra) { $1 }
        return MCP.Tool(name: name, description: "\(name) 的说明",
                        inputSchema: ["type": "object", "properties": .object(properties), "required": ["text"]])
    }

    private func text(_ value: String, error: Bool? = nil) -> Reply {
        (content: [.text(text: value, annotations: nil, _meta: nil)], isError: error)
    }

    private func client(_ connector: FakeConnector, clock: ManualClock, log: ProblemLog,
                        callTimeout: Duration = .seconds(5), idleTimeout: Duration = .seconds(600)) -> MCPClient {
        var options = MCPClient.Options()
        options.clock = clock
        options.callTimeout = callTimeout
        options.idleTimeout = idleTimeout
        return MCPClient(options: options, connector: connector, onProblem: { log.add($0) })
    }

    private func mount(_ client: MCPClient, _ servers: [String] = ["lab"], config: MCPConfig? = nil) async -> any ToolExecuting {
        let config = config ?? MCPConfig(servers: [lab])
        return client.tools(servers: servers, config: { config })
    }

    @Test("开工:连一次、取清单、工具按 mcp__server__tool 命名;再开工沿用同一条连接")
    func preparesOnce() async throws {
        let connector = FakeConnector([.success(FakeConnection(tools: [tool("echo"), tool("fail")]) { _ in self.text("好") })])
        let tools = await mount(client(connector, clock: ManualClock(), log: ProblemLog()))
        #expect(tools.specs.isEmpty) // 还没开工
        await tools.prepare()
        #expect(tools.specs.map(\.name) == ["mcp__lab__echo", "mcp__lab__fail"])
        #expect(tools.specs[0].description == "echo 的说明")
        #expect(tools.specs[0].parameters.map(\.name) == ["text"])
        await tools.prepare()
        #expect(connector.connectCount == 1)
    }

    @Test("拉不起:报一次并退避;退避期间不试也不重报;过了退避再试")
    func failedStartBacksOff() async throws {
        let clock = ManualClock()
        let log = ProblemLog()
        let connector = FakeConnector([.failure(MCPClientError.commandNotFound("npx", searched: "/usr/bin")),
                                       .failure(MCPClientError.launchFailed("又不行"))])
        let tools = await mount(client(connector, clock: clock, log: log))
        await tools.prepare()
        #expect(tools.specs.isEmpty)
        #expect(connector.connectCount == 1)
        #expect(log.all == [MCPProblem(server: "lab", kind: .failedToStart,
                                       message: "没启动好(找不到命令「npx」(找过:/usr/bin)),2秒后再试")])
        await tools.prepare()
        #expect(connector.connectCount == 1 && log.all.count == 1)
        clock.advance(.seconds(3))
        await tools.prepare()
        #expect(connector.connectCount == 2)
        #expect(log.all.count == 2)
        #expect(log.all[1].message == "没启动好(又不行),4秒后再试")
    }

    @Test("环境变量没定义:拉不起时报出是哪几个,不带值")
    func unresolvedVariables() async throws {
        let log = ProblemLog()
        let connector = FakeConnector([.failure(MCPConfigProblem.unresolvedVariables(["TOKEN", "HOME_X"]))])
        let server = MCPServerConfig(name: "lab", transport: .http(url: URL(string: "https://a.example/")!,
                                                                   headers: ["Authorization": "Bearer ${TOKEN}"]))
        let tools = await mount(client(connector, clock: ManualClock(), log: log), config: MCPConfig(servers: [server]))
        await tools.prepare()
        #expect(log.all.first?.message == "没启动好(环境变量没定义:TOKEN、HOME_X"
            + "(从 Finder 启动的 app 拿不到登录 shell 里设的变量,可用 launchctl setenv)),2秒后再试")
    }

    @Test("进程退出:报崩溃并带 stderr 的最后几行;之后的调用说没连上;过了退避再开工就重连")
    func crashReconnects() async throws {
        let clock = ManualClock()
        let log = ProblemLog()
        let first = FakeConnection(tools: [tool("echo")]) { _ in self.text("旧连接") }
        first.stderr = ["line 1", "line 2"]
        let second = FakeConnection(tools: [tool("echo")]) { _ in self.text("新连接") }
        let connector = FakeConnector([.success(first), .success(second)])
        let tools = await mount(client(connector, clock: clock, log: log))
        await tools.prepare()
        let name = tools.specs[0].name
        #expect(try await tools.execute(ToolCall(id: "", name: name, arguments: .object(["text": .string("a")]))).detail == "旧连接")

        first.closeFromServer()
        await log.wait(1)
        #expect(log.all == [MCPProblem(server: "lab", kind: .crashed, message: "进程退出了", stderrTail: ["line 1", "line 2"])])
        let refused = try await tools.execute(ToolCall(id: "", name: name, arguments: .object(["text": .string("a")])))
        #expect(!refused.ok && refused.detail.contains("没连上"))
        await tools.prepare()
        #expect(connector.connectCount == 1) // 退避中不重连
        clock.advance(.seconds(3))
        await tools.prepare()
        #expect(connector.connectCount == 2)
        #expect(try await tools.execute(ToolCall(id: "", name: name, arguments: .object(["text": .string("a")]))).detail == "新连接")
        #expect(first.disconnectCount == 0) // 已经没了的那条不用再断
    }

    @Test("调用超时:结果标「不确定」并说别盲目重试,报超时并断开;下次开工重连")
    func callTimesOut() async throws {
        let clock = ManualClock()
        let log = ProblemLog()
        let slow = FakeConnection(tools: [tool("echo")]) { _ in
            try await Task.sleep(for: .seconds(3600))
            return self.text("晚了")
        }
        slow.stderr = ["卡住了"]
        let connector = FakeConnector([.success(slow), .success(FakeConnection(tools: [tool("echo")]) { _ in self.text("好") })])
        let tools = await mount(client(connector, clock: clock, log: log, callTimeout: .milliseconds(200)))
        await tools.prepare()
        let result = try await tools.execute(ToolCall(id: "", name: "mcp__lab__echo", arguments: .object(["text": .string("a")])))
        #expect(!result.ok && result.effect == .uncertain)
        #expect(result.detail.contains("超时") && result.detail.contains("不要盲目重试"))
        #expect(slow.disconnectCount == 1)
        #expect(log.all == [MCPProblem(server: "lab", kind: .timedOut, message: "调用「echo」不到 1 秒没回话,已断开", stderrTail: ["卡住了"])])
        clock.advance(.seconds(3))
        await tools.prepare()
        #expect(connector.connectCount == 2)
    }

    @Test("调用中途运行被停止:结果标「不确定」;连接不动、不算出事")
    func callCancelled() async throws {
        let connection = FakeConnection(tools: [tool("echo")]) { _ in
            try await Task.sleep(for: .seconds(3600))
            return self.text("晚了")
        }
        let log = ProblemLog()
        let tools = await mount(client(FakeConnector([.success(connection)]), clock: ManualClock(), log: log))
        await tools.prepare()
        let running = Task {
            try await tools.execute(ToolCall(id: "", name: "mcp__lab__echo", arguments: .object(["text": .string("a")])))
        }
        // 等调用真的走进连接(不按时长睡):拿不到就到点报红,后面取消的断言也就没意义了
        await TestWaits.until { !connection.received.isEmpty }
        running.cancel()
        let result = try await TestWaits.result(running)
        #expect(!result.ok && result.effect == .uncertain)
        #expect(result.detail.contains("任务被停止"))
        #expect(connection.disconnectCount == 0)
        #expect(log.all.isEmpty)
    }

    @Test("调用:参数按 schema 转回后发给 server;回包的文字给模型;isError 按失败;server 自己报的错也按失败")
    func calls() async throws {
        let connection = FakeConnection(tools: [tool("echo", extra: ["count": ["type": "integer"]])]) { name in
            switch name {
            case "echo": return self.text("收到")
            default: return self.text("不给做", error: true)
            }
        }
        let connector = FakeConnector([.success(connection)])
        let tools = await mount(client(connector, clock: ManualClock(), log: ProblemLog()))
        await tools.prepare()
        let echo = try await tools.execute(ToolCall(id: "", name: "mcp__lab__echo",
                                                    arguments: .object(["text": .string("你好"), "count": .string("3")])))
        #expect(echo == .success("收到"))
        #expect(connector.connectCount == 1)
        // schema 里没有的参数原样带上
        let extra = try await tools.execute(ToolCall(id: "", name: "mcp__lab__echo",
                                                     arguments: .object(["text": .string("x"), "other": .array([.bool(true)])])))
        #expect(extra.ok)
        #expect(connection.received.map(\.name) == ["echo", "echo"])
        #expect(connection.received[0].arguments == ["text": .string("你好"), "count": .int(3)])
        #expect(connection.received[1].arguments == ["text": .string("x"), "other": .array([.bool(true)])])
    }

    @Test("参数不合要求的:不发给 server,以失败回喂模型")
    func badArgumentsNeverLeave() async throws {
        let connection = FakeConnection(tools: [tool("echo")]) { _ in self.text("不该到这") }
        let connector = FakeConnector([.success(connection)])
        let tools = await mount(client(connector, clock: ManualClock(), log: ProblemLog()))
        await tools.prepare()
        let result = try await tools.execute(ToolCall(id: "", name: "mcp__lab__echo", arguments: .object(["count": .string("x")])))
        #expect(!result.ok && result.detail.contains("参数不合要求:缺少必填的参数 text"))
        #expect(connection.received.isEmpty)
        let unknown = try await tools.execute(ToolCall(id: "", name: "mcp__lab__ghost", arguments: .object([:])))
        #expect(!unknown.ok && unknown.detail.contains("不可用"))
    }

    @Test("给 agent 读的一句话:说清是哪个 server、出了什么事、它的工具这次用不用得了")
    func agentNoticeLines() {
        #expect(MCPProblem(server: "lab", kind: .notConfigured, message: "agent 挂载了它,mcp.json 里没有这个 server").agentNotice
            == "MCP server「lab」在 mcp.json 里找不到,挂载它的工具这次没挂上。")
        #expect(MCPProblem(server: "lab", kind: .failedToStart, message: "没启动好(找不到命令「npx」),2秒后再试").agentNotice
            == "MCP server「lab」没启动好(找不到命令「npx」),2秒后再试,挂载它的工具这次没挂上。")
        #expect(MCPProblem(server: "lab", kind: .crashed, message: "进程退出了").agentNotice
            == "MCP server「lab」进程退出了,它的工具现在用不了,要等它重新连上。")
        #expect(MCPProblem(server: "lab", kind: .timedOut, message: "调用「echo」60 秒没回话,已断开").agentNotice
            == "MCP server「lab」调用「echo」60 秒没回话,已断开,它的工具现在用不了,要等它重新连上。")
    }

    @Test("agent 挂了 mcp.json 里没有的 server:报一次「没配置」,不每个任务都报;配上之后清掉")
    func notConfiguredReportedOnce() async throws {
        let log = ProblemLog()
        let connector = FakeConnector([.success(FakeConnection(tools: [tool("echo")]) { _ in self.text("好") })])
        let client = client(connector, clock: ManualClock(), log: log)
        let tools = client.tools(servers: ["lab", "ghost"], config: { MCPConfig(servers: [self.lab]) })
        await tools.prepare()
        await tools.prepare()
        #expect(log.all == [MCPProblem(server: "ghost", kind: .notConfigured, message: "agent 挂载了它,mcp.json 里没有这个 server")])
    }

    @Test("同名 server 的定义换了:旧的断开,按新定义重连")
    func definitionChangeReconnects() async throws {
        let clock = ManualClock()
        let first = FakeConnection(tools: [tool("echo")]) { _ in self.text("一") }
        let second = FakeConnection(tools: [tool("echo")]) { _ in self.text("二") }
        let connector = FakeConnector([.success(first), .success(second)])
        let client = client(connector, clock: clock, log: ProblemLog())
        let config = ConfigBox(MCPConfig(servers: [lab]))
        let tools = client.tools(servers: ["lab"], config: { config.value })
        await tools.prepare()
        config.value = MCPConfig(servers: [MCPServerConfig(name: "lab", transport: .stdio(command: "/bin/false", args: [], env: [:]))])
        await tools.prepare()
        #expect(connector.connectCount == 2)
        #expect(first.disconnectCount == 1)
        #expect(try await tools.execute(ToolCall(id: "", name: "mcp__lab__echo", arguments: .object(["text": .string("a")]))).detail == "二")
    }

    @Test("空闲超过时限就断开;下次开工再连")
    func idleReaps() async throws {
        let clock = ManualClock()
        let first = FakeConnection(tools: [tool("echo")]) { _ in self.text("好") }
        let connector = FakeConnector([.success(first), .success(FakeConnection(tools: [tool("echo")]) { _ in self.text("又来了") })])
        let client = client(connector, clock: clock, log: ProblemLog(), idleTimeout: .seconds(60))
        let tools = await mount(client)
        await tools.prepare()
        clock.advance(.seconds(30))
        await client.reapIdle()
        #expect(first.disconnectCount == 0) // 还没到
        clock.advance(.seconds(31))
        await client.reapIdle()
        #expect(first.disconnectCount == 1)
        await tools.prepare()
        #expect(connector.connectCount == 2)
        #expect(tools.specs.map(\.name) == ["mcp__lab__echo"])
    }

    @Test("同一个 server 的两个工具清洗后撞名(如「a b」与「a.b」):后到的名字尾部补哈希,两个都留着,调用按原名各走各的")
    func collisionsWithinServer() async throws {
        let connector = FakeConnector([.success(FakeConnection(tools: [tool("a b"), tool("a.b")]) { name in
            self.text(name)
        })])
        let tools = await mount(client(connector, clock: ManualClock(), log: ProblemLog()))
        await tools.prepare()
        let names = tools.specs.map(\.name)
        #expect(names.count == 2)
        #expect(names.first == "mcp__lab__a_b")
        #expect(names.last?.hasPrefix("mcp__lab__a_b-") == true)
        let first = try await tools.execute(ToolCall(id: "", name: names[0], arguments: .object(["text": .string("a")])))
        let second = try await tools.execute(ToolCall(id: "", name: names[1], arguments: .object(["text": .string("a")])))
        #expect(first == .success("a b"))
        #expect(second == .success("a.b"))
    }

    @Test("开工时任务被停止:不算没启动好——不报、不退避,下一件任务照常连")
    func prepareCancelled() async throws {
        let clock = ManualClock()
        let log = ProblemLog()
        var options = MCPClient.Options()
        options.clock = clock
        let connector = StallingConnector([FakeConnection(tools: [tool("echo")]) { _ in self.text("好") },
                                           FakeConnection(tools: [tool("echo")]) { _ in self.text("好") }])
        let client = MCPClient(options: options, connector: connector, onProblem: { log.add($0) })
        let tools = client.tools(servers: ["lab"], config: { MCPConfig(servers: [self.lab]) })

        let preparing = Task { await tools.prepare() }
        // 等 prepare 真正卡进握手(不按时长睡):没走进去就到点报红
        await TestWaits.until { connector.startedCount == 1 }
        preparing.cancel()
        _ = await TestWaits.finished(preparing)
        #expect(tools.specs.isEmpty)
        #expect(log.all.isEmpty)

        // 没有退避:马上再开工照常去连
        connector.delay = .zero
        await tools.prepare()
        #expect(tools.specs.map(\.name) == ["mcp__lab__echo"])
        #expect(log.all.isEmpty)
    }

    @Test("调用时传输层出了问题(请求没送到、回包没收到、连接断了):按「可能已执行」回喂;server 明明白白回的错按失败,连接不断")
    func transportFailures() async throws {
        let connection = FakeConnection(tools: [tool("drop"), tool("gone"), tool("bad"), tool("boom")]) { name in
            switch name {
            case "drop": throw MCPError.transportError(URLError(.networkConnectionLost))
            case "gone": throw MCPError.connectionClosed
            case "bad": throw MCPError.invalidParams("text 要是字符串")
            default: throw MCPError.internalError("server 内部出错")
            }
        }
        let tools = await mount(client(FakeConnector([.success(connection)]), clock: ManualClock(), log: ProblemLog()))
        await tools.prepare()
        func call(_ name: String) async throws -> ToolResult {
            try await tools.execute(ToolCall(id: "", name: "mcp__lab__\(name)", arguments: .object(["text": .string("a")])))
        }
        let dropped = try await call("drop")
        #expect(dropped.effect == .uncertain)
        #expect(dropped.detail.contains("连接断了") && dropped.detail.contains("不要盲目重试"))
        #expect(try await call("gone").effect == .uncertain)
        let bad = try await call("bad")
        #expect(bad.effect == nil && bad.detail.contains("失败"))
        #expect(try await call("boom").effect == nil)
        #expect(connection.disconnectCount == 0)
    }

    @Test("哪些失败算「不知道做没做」")
    func uncertainKinds() {
        #expect(MCPSession.mayHaveRun(MCPError.transportError(URLError(.notConnectedToInternet))))
        #expect(MCPSession.mayHaveRun(MCPError.connectionClosed))
        #expect(MCPSession.mayHaveRun(MCPError.internalError("Client disconnected")))
        #expect(MCPSession.mayHaveRun(URLError(.timedOut)))
        #expect(!MCPSession.mayHaveRun(MCPError.internalError("server 内部出错")))
        #expect(!MCPSession.mayHaveRun(MCPError.invalidParams("x")))
        #expect(!MCPSession.mayHaveRun(MCPError.methodNotFound("y")))
        #expect(!MCPSession.mayHaveRun(MCPError.serverError(code: 1, message: "z")))
    }

    @Test("退出前全部断开")
    func shutdownDisconnects() async throws {
        let a = FakeConnection(tools: [tool("echo")]) { _ in self.text("a") }
        let b = FakeConnection(tools: [tool("echo")]) { _ in self.text("b") }
        let connector = FakeConnector([.success(a), .success(b)])
        let client = client(connector, clock: ManualClock(), log: ProblemLog())
        let beta = MCPServerConfig(name: "beta", transport: .stdio(command: "/bin/true", args: [], env: [:]))
        let tools = await mount(client, ["lab", "beta"], config: MCPConfig(servers: [lab, beta]))
        await tools.prepare()
        await client.shutdown()
        #expect(a.disconnectCount == 1 && b.disconnectCount == 1)
    }
}

/// 限时等待:输掉的那一路不能拖住调用方(端到端里 SDK 的在途请求不理会取消,任务组写法会永远等在那)
@Suite("MCPServer:限时等待", .timeLimit(.minutes(5)))
struct MCPTimeoutTests {
    /// 不理会取消的操作:测试放行之前一直不返回
    private final class Stubborn: Sendable {
        private let released = Mutex(false)

        func run() async -> Int {
            while !released.withLock({ $0 }) { try? await Task.sleep(for: .milliseconds(20)) }
            return 1
        }

        func release() { released.withLock { $0 = true } }
    }

    @Test("操作不理会取消:到点就回超时,不等它")
    func timesOutWithoutWaiting() async throws {
        let stubborn = Stubborn() // 测完才放行:要是等它,这里就永远不返回
        defer { stubborn.release() }
        let caller = Task { try await withTimeout({ await stubborn.run() }, within: .milliseconds(100)) }
        await #expect(throws: MCPClientError.timedOut) { try await TestWaits.result(caller) }
    }

    @Test("先完成就给结果;调用方被停止就抛取消,同样不等")
    func completesOrCancels() async throws {
        let quick = try await withTimeout({ 42 }, within: .seconds(60))
        #expect(quick == 42)

        let stubborn = Stubborn()
        defer { stubborn.release() }
        let caller = Task { try await withTimeout({ await stubborn.run() }, within: .seconds(600)) }
        try await Task.sleep(for: .milliseconds(100))
        caller.cancel()
        await #expect(throws: CancellationError.self) { try await TestWaits.result(caller) }
    }

    /// 操作被起了几次
    private actor Started {
        var count = 0
        func bump() { count += 1 }
    }

    @Test("进来之前就已经被停止:操作根本不起,再快也交不回结果(重复两千次:机器忙的时候停止信号会晚于操作到)")
    func cancelledBeforeEnteringNeverStartsTheOperation() async throws {
        let started = Started()
        for _ in 0..<2_000 {
            let caller = Task { () -> Int in
                withUnsafeCurrentTask { $0?.cancel() }
                return try await withTimeout({ await started.bump(); return 42 }, within: .seconds(60))
            }
            await #expect(throws: CancellationError.self) { try await TestWaits.result(caller) }
        }
        #expect(await started.count == 0)
    }
}
