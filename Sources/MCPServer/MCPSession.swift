import AgentCore
import Foundation
import MCP

// MARK: - 一个 server 的会话

/// 一个 server 的连接与状态(ADR-0018 第 2、5 条):用到才连、取工具清单、转发调用;拉不起或中途退出后退避重连;
/// 空闲一阵就断开(ADR-0018 Consequences:生命周期跟着挂载它的 agent 走,不做常驻的 server 池)
actor MCPSession {
    private let server: MCPServerConfig
    private let connector: any MCPConnecting
    private let callTimeout: Duration
    private let clock: any SessionClock
    private let onProblem: @Sendable (MCPProblem) async -> Void

    private var connection: (any MCPConnection)?
    private var projections: [MCPToolProjection] = []
    private var lastUsed: ContinuousClock.Instant
    /// 连着几次没连上;退避多久按它算
    private var failures = 0
    private var blockedUntil: ContinuousClock.Instant?
    /// 每条连接一个号:进程退出的回调拿它对上「是不是现在这条」
    private var generation = 0
    /// 开工连过没有(重新加载后新建的会话还没连过:在跑的任务调用时现连,见 call)
    private var attempted = false
    /// 正在等 server 回话的调用数;收掉旧会话(retire)等它归零再断开
    private var inFlight = 0
    private var idleWaiters: [CheckedContinuation<Void, Never>] = []
    /// 已被重新加载收掉:之后不再接调用
    private var retired = false
    /// 要用户登录才用得了;连上了就清掉。登录与退出都换一条会话
    private(set) var loginProblem: MCPLoginError?
    /// 正在进行的那一次连接(只起一个,别人等它;每次一个号)与等它的人数
    private var connecting: (id: Int, task: Task<[MCPToolProjection], Never>)?
    private var attempts = 0
    private var connectWaiters = 0
    /// 测试用:等「等连接结果的人」到了几个(waitUntilWaiting)
    private var waiterWatchers: [(count: Int, continuation: CheckedContinuation<Void, Never>)] = []

    init(server: MCPServerConfig, connector: any MCPConnecting, callTimeout: Duration, clock: any SessionClock,
         onProblem: @escaping @Sendable (MCPProblem) async -> Void) {
        self.server = server
        self.connector = connector
        self.callTimeout = callTimeout
        self.clock = clock
        self.onProblem = onProblem
        lastUsed = clock.now
    }

    /// 退避的时长:2、4、8…最多 60 秒
    static func backoff(after failures: Int) -> Duration {
        .seconds(min(1 << min(max(failures, 1), 6), 60))
    }

    /// 连上(已经连着就沿用)并取工具清单。连不上的退避一阵再试,这次先给空;退避期间来的不试、也不重报。
    /// 正在连的(另一件任务开工、或在跑的任务调用时现连)不另起一次:等那一次的结果。等的人都被停止了才取消那次连接
    func prepare() async -> [MCPToolProjection] {
        lastUsed = clock.now
        attempted = true
        guard !retired else { return [] }
        if let link = connection {
            // 进程刚退、退出的回调还没排到:不把一份用不了的清单交出去
            return link.isPeerGone ? [] : projections
        }
        let attempt: (id: Int, task: Task<[MCPToolProjection], Never>)
        if let connecting {
            attempt = connecting
        } else {
            if let blockedUntil, clock.now < blockedUntil { return [] }
            attempts += 1
            let id = attempts
            attempt = (id, Task { await self.connectOnce(id: id) })
            connecting = attempt
            connectWaiters = 0
        }
        connectWaiters += 1
        let ready = waiterWatchers.filter { $0.count <= connectWaiters }
        waiterWatchers.removeAll { $0.count <= connectWaiters }
        ready.forEach { $0.continuation.resume() }
        // 被停止的等待者当场回空,不陪着等那次连接做完(别人还在等的话,连接照常做完)
        let claim = WaiterClaim()
        let outcome = OneShot<[MCPToolProjection]>()
        Task { outcome.resolve(await attempt.task.value) }
        let result = await withTaskCancellationHandler {
            await outcome.value()
        } onCancel: {
            outcome.resolve([])
            if claim.take() { Task { await self.waiterLeft(attempt: attempt.id, cancelled: true) } }
        }
        if claim.take() { waiterLeft(attempt: attempt.id, cancelled: false) }
        return result
    }

    /// 一个等连接结果的人走了。被停止走的、且这次连接已没人在等:取消它并放下——之后来的另起一次,
    /// 不去等一个已经取消、结果注定是空的连接
    private func waiterLeft(attempt id: Int, cancelled: Bool) {
        guard connecting?.id == id else { return }
        connectWaiters -= 1
        guard cancelled, connectWaiters == 0 else { return }
        connecting?.task.cancel()
        connecting = nil
    }

    /// 测试用:等到正在等连接结果的人有 `count` 个
    func waitUntilWaiting(_ count: Int) async {
        guard connectWaiters < count || connecting == nil else { return }
        await withCheckedContinuation { waiterWatchers.append((count, $0)) }
    }

    /// 连一次(prepare 里只起一个)。连上之前会话被收掉(重新加载)或换了界号的,这条连接不要了、当场断开——
    /// 不断开就成了没人管的进程
    private func connectOnce(id: Int) async -> [MCPToolProjection] {
        defer { if connecting?.id == id { connecting = nil } }
        generation += 1
        let opened = generation
        var link: (any MCPConnection)?
        do {
            let connected = try await connector.connect(server, timeout: .seconds(server.startupSeconds)) { [weak self] in
                guard let self else { return }
                Task { await self.connectionClosed(generation: opened) }
            }
            link = connected
            let tools = try await withTimeout({ try await connected.listTools() }, within: .seconds(server.startupSeconds))
            guard !retired, generation == opened else {
                await connected.disconnect()
                return []
            }
            connection = connected
            projections = MCPToolProjection.all(server: server.name, tools: tools)
            failures = 0
            blockedUntil = nil
            loginProblem = nil
            return projections
        } catch is CancellationError {
            // 这件任务开工时被停止(或会话被收掉):不算没启动好,不退避、不报;没建完的连接收掉
            await link?.disconnect()
            return []
        } catch {
            await link?.disconnect()
            guard !retired else { return [] }
            failures += 1
            blockedUntil = clock.now + Self.backoff(after: failures)
            // 等用户登录的照样退避(钩子每次都会来连),只是不说几秒后再试:登录之后换的是新会话,马上就能连
            if await reportsLogin(error) { return [] }
            await onProblem(MCPProblem(server: server.name, kind: .failedToStart,
                                       message: "没启动好(\(Self.describe(error))),\(Self.backoff(after: failures).seconds)秒后再试",
                                       stderrTail: link?.stderrTail ?? []))
            return []
        }
    }

    func call(toolName: String, arguments: [String: MCP.Value]) async -> ToolResult {
        lastUsed = clock.now
        guard !retired else { return Self.retiredFailure(server.name) }
        // 先记在途:收掉会话(retire)要等现连与调用都走完,才断开
        inFlight += 1
        defer {
            inFlight -= 1
            if inFlight == 0 {
                idleWaiters.forEach { $0.resume() }
                idleWaiters = []
            }
        }
        // 重新加载后新建的会话(这件任务开工时连的是旧会话),或别人正在连:按新配置现连一次 / 等那一次
        if connection == nil, !attempted || connecting != nil { _ = await prepare() }
        guard !retired else { return Self.retiredFailure(server.name) }
        return await forward(toolName: toolName, arguments: arguments)
    }

    static func retiredFailure(_ server: String) -> ToolResult {
        .failure("MCP 配置刚重新加载,「\(server)」的旧连接已收掉;这次调用没有发出,可以再调一次")
    }

    private func forward(toolName: String, arguments: [String: MCP.Value]) async -> ToolResult {
        guard let link = connection else {
            if let loginProblem {
                return .failure("MCP server「\(server.name)」\(loginProblem.agentText);这次调用没有发出")
            }
            return .failure("MCP server「\(server.name)」没连上(上一次没启动好,或它已经退出),这件任务里用不了它的工具")
        }
        do {
            let reply = try await withTimeout({ try await link.callTool(name: toolName, arguments: arguments) }, within: callTimeout)
            return MCPToolProjection.result(content: reply.content, isError: reply.isError, structuredContent: nil)
        } catch is CancellationError {
            // 这次运行被停止:调用发没发出去、做没做都不知道
            return ToolResult(ok: false, detail: "调用 MCP 工具「\(server.name) / \(toolName)」时任务被停止,server 那边可能已经执行了",
                              effect: .uncertain)
        } catch MCPClientError.timedOut {
            // 等到时限:server 多半卡住了。断开(本地进程收尾),下次用到再重连;调用可能已经在它那边执行了
            await drop()
            await onProblem(MCPProblem(server: server.name, kind: .timedOut,
                                       message: "调用「\(toolName)」\(callTimeout.spoken)没回话,已断开", stderrTail: link.stderrTail))
            return ToolResult(ok: false, detail: "调用 MCP 工具「\(server.name) / \(toolName)」超时(\(callTimeout.spoken)内没回话),"
                + "已断开;它可能已经执行了,不要盲目重试", effect: .uncertain)
        } catch {
            // 对端没了(SDK 断开时在途的请求都以错误结束)、请求没送到或回包没收到、server 自己报的错,都在这里。
            // 前两种做没做不知道:调用这一路可能比退出的回调先回到会话层,所以除了会话层记下的,还看连接自己的标记
            let exited = connection == nil || link.isPeerGone
            let reason = Self.describe(error)
            if let problem = error as? MCPLoginError {
                _ = await reportsLogin(problem)
                return .failure("MCP server「\(server.name)」\(problem.agentText);「\(toolName)」没有执行")
            }
            if exited {
                return ToolResult(ok: false, detail: "调用 MCP 工具「\(server.name) / \(toolName)」时 server 退出了(\(reason));"
                    + "它可能已经执行了,不要盲目重试", effect: .uncertain)
            }
            if Self.mayHaveRun(error) {
                return ToolResult(ok: false, detail: "调用 MCP 工具「\(server.name) / \(toolName)」时连接断了(\(reason));"
                    + "请求可能已经到了 server,它可能已经执行了,不要盲目重试", effect: .uncertain)
            }
            return .failure("调用 MCP 工具「\(server.name) / \(toolName)」失败:\(reason)")
        }
    }

    /// 是「要用户登录」就报上去(同一条会话里调几次只报一次),返回 true
    private func reportsLogin(_ error: any Error) async -> Bool {
        guard let problem = error as? MCPLoginError, case .required = problem else { return false }
        guard connection == nil || loginProblem == nil else { return true }
        loginProblem = problem
        await onProblem(MCPProblem(server: server.name, kind: .loginRequired, message: problem.localizedDescription))
        return true
    }

    /// 这次失败是不是「不知道做没做」:请求没送出去、回包没收到、连接中途断了都算;server 明明白白回了错的
    /// (参数不对、没有这个方法……)不算,那是确定没做
    static func mayHaveRun(_ error: Error) -> Bool {
        switch error {
        case MCPError.transportError, MCPError.connectionClosed: true
        case MCPError.internalError(let detail): detail == "Client disconnected"
        case is URLError: true
        default: false
        }
    }

    /// 主动断开:换界号、放下引用——进程退出的回调因此对不上,不当作崩溃
    private func drop() async {
        generation += 1
        let link = connection
        connection = nil
        projections = []
        await link?.disconnect()
    }

    func disconnect() async { await drop() }

    /// 现在连着没有(重新加载时数「断开了几个」)
    var isConnected: Bool { connection != nil }

    /// 重新加载时收掉这条会话:不再接新调用;在途的调用等它们交回结果(每次最多等调用时限,超时那一路自己会断开),
    /// 再断开连接、收掉本地进程。不打断在途调用:断开会让它以「server 退出了、可能已执行」收场,比等它做完更糟
    func retire() async {
        retired = true
        connecting?.task.cancel() // 还在连的不等:连上了也会被 connectOnce 当场断开
        while inFlight > 0 {
            await withCheckedContinuation { idleWaiters.append($0) }
        }
        await drop()
    }

    /// 空闲超过 `limit` 就断开(ADR-0018 Consequences:idle 退出)
    func reapIfIdle(for limit: Duration) async {
        guard connection != nil, clock.now - lastUsed > limit else { return }
        await drop()
    }

    private func connectionClosed(generation: Int) async {
        guard generation == self.generation, let link = connection else { return }
        connection = nil
        projections = []
        failures += 1
        blockedUntil = clock.now + Self.backoff(after: failures)
        await onProblem(MCPProblem(server: server.name, kind: .crashed, message: "进程退出了", stderrTail: link.stderrTail))
    }

    static func describe(_ error: Error) -> String {
        switch error {
        case MCPClientError.timedOut: "等到时限也没回话"
        case MCPClientError.launchFailed(let reason): reason
        case MCPClientError.commandNotFound(let command, let searched):
            "找不到命令「\(command)」(找过:\(searched))"
        case MCPConfigProblem.unresolvedVariables(let names):
            "环境变量没定义:\(names.joined(separator: "、"))(从 Finder 启动的 app 拿不到登录 shell 里设的变量,可用 launchctl setenv)"
        case MCPConfigProblem.missingStoredValues(let names):
            "钥匙串里没有 \(names.joined(separator: "、")) 的值:在设置的「Agent 配置」里编辑这个 server,重新填一次"
        default:
            (error as? MCPError).map { "\($0)" } ?? error.localizedDescription
        }
    }
}

extension Duration {
    /// 整秒(提示里用)
    var seconds: Int { Int(components.seconds) }
    /// 给人看的时长:满一秒说几秒,不满一秒说「不到 1 秒」
    var spoken: String { seconds >= 1 ? "\(seconds) 秒" : "不到 1 秒" }
}

extension MCPSession {
    /// 这条会话是不是按这份定义建的
    func matches(_ server: MCPServerConfig) -> Bool {
        self.server == server
    }
}

/// 等连接结果的一个人:被停止的回调与正常返回两条路只有一条算数(谁先拿到谁算)
private final class WaiterClaim: @unchecked Sendable {
    private let lock = NSLock()
    private var taken = false
    func take() -> Bool { lock.withLock { defer { taken = true }; return !taken } }
}

/// 只放行一次的结果:先 resolve 的算数,之后的忽略;value() 在 resolve 之前挂着
final class OneShot<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var result: T?
    private var waiting: CheckedContinuation<T, Never>?

    func resolve(_ value: T) {
        let continuation: CheckedContinuation<T, Never>? = lock.withLock {
            guard result == nil else { return nil }
            result = value
            defer { waiting = nil }
            return waiting
        }
        continuation?.resume(returning: value)
    }

    func value() async -> T {
        await withCheckedContinuation { continuation in
            let ready: T? = lock.withLock {
                if result == nil { waiting = continuation }
                return result
            }
            if let ready { continuation.resume(returning: ready) }
        }
    }
}
