import AgentCore
import Darwin
import Foundation
import MCP

// MARK: - 失败与问题

/// 客户端这边的失败(拉不起、找不到命令、等到时限)
public enum MCPClientError: Error, Equatable, Sendable {
    /// 等到时限也没回话
    case timedOut
    /// 进程拉不起来
    case launchFailed(String)
    /// 配置里的命令在 PATH 里找不到
    case commandNotFound(String, searched: String)
}

/// 一件值得告诉用户的事(ADR-0018 第 2 条「stderr 入事件日志」:只在出事时报,带 stderr 的最后几行;
/// 平时 server 刷的日志不逐行报——有的 server 一启动就刷几百行)
public struct MCPProblem: Sendable, Equatable {
    public enum Kind: String, Sendable, Equatable {
        /// agent 挂载了它,mcp.json 里却没有这个 server
        case notConfigured = "notConfigured"
        /// 拉不起或连不上(命令找不到、启动超时、握手失败……)
        case failedToStart = "failedToStart"
        /// 连上之后进程退出了
        case crashed = "crashed"
        /// 调用等到时限也没回话,已断开
        case timedOut = "timedOut"
    }

    public let server: String
    public let kind: Kind
    /// 给人看的说明(不含密钥)
    public let message: String
    /// 本地 server 的 stderr 最后几行(远程的为空)
    public let stderrTail: [String]

    public init(server: String, kind: Kind, message: String, stderrTail: [String] = []) {
        self.server = server
        self.kind = kind
        self.message = message
        self.stderrTail = stderrTail
    }
}

/// 最多等 `timeout` 这么久:`operation` 先完成就把它的结果给调用方,到点先到就抛 `MCPClientError.timedOut`;
/// 调用方自己被停止(CancellationError)同理。
///
/// 输掉的那一路不等:操作多半卡在不理会取消的等待上(SDK 的在途请求、握手),等它就是永远等——
/// 调用方随后会断开连接或收掉进程,让它在途的请求以错误结束。调用方被停止时也按输掉处理
func withTimeout<T: Sendable>(_ operation: @escaping @Sendable () async throws -> T, within timeout: Duration) async throws -> T {
    let race = RaceFinish<T>()
    race.track(Task {
        do { race.finish(.success(try await operation())) }
        catch { race.finish(.failure(error)) }
    })
    race.track(Task {
        do { try await Task.sleep(for: timeout) } catch { return }
        race.finish(.failure(MCPClientError.timedOut))
    })
    return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { race.attach($0) }
    } onCancel: {
        race.finish(.failure(CancellationError()))
    }
}

/// 两路赛跑的终点:只放行一次,先到的把结果交出去并取消另一路
private final class RaceFinish<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?
    private var tasks: [Task<Void, Never>] = []
    private var result: Result<T, Error>?

    /// 调用方到了,挂上等结果的入口;已经分出胜负就直接放行
    func attach(_ continuation: CheckedContinuation<T, Error>) {
        let settled: Result<T, Error>? = lock.withLock {
            guard let result else {
                self.continuation = continuation
                return nil
            }
            return result
        }
        if let settled { continuation.resume(with: settled) }
    }

    func track(_ task: Task<Void, Never>) {
        let tooLate: Bool = lock.withLock {
            tasks.append(task)
            return result != nil
        }
        if tooLate { task.cancel() }
    }

    func finish(_ outcome: Result<T, Error>) {
        let (waiting, others): (CheckedContinuation<T, Error>?, [Task<Void, Never>]) = lock.withLock {
            guard result == nil else { return (nil, []) }
            result = outcome
            let found = continuation
            continuation = nil
            let all = tasks
            tasks = []
            return (found, all)
        }
        // 先取消另一路再放行:输家要是还活着,也不该再有机会改写结果
        others.forEach { $0.cancel() }
        waiting?.resume(with: outcome)
    }
}

// MARK: - 登录 shell 的 PATH

/// 在登录 shell 的 PATH 里找命令(同 run_script:`$SHELL -l -c`,拿到 Homebrew 等的 PATH)。
/// 从 Finder 启动的 app 没有 shell 里配的 PATH,按名字找 npx、uvx 多半找不到。登录 shell 只问一次(最多等 5 秒),之后沿用;
/// 问不到就只用 app 自己的 PATH
public struct LoginShellPath: Sendable {
    /// 组装根用的那一份(进程里只问一次登录 shell)
    public static let shared = LoginShellPath()

    /// 问到的 PATH(let 的引用类型,锁保护)
    private let cache = PathCache()

    public init() {}

    public func resolve(_ command: String, environment: [String: String]) async throws -> String {
        if command.contains("/") {
            guard FileManager.default.isExecutableFile(atPath: command) else {
                throw MCPClientError.commandNotFound(command, searched: "它不是可执行文件")
            }
            return command
        }
        let home = environment["HOME"] ?? ""
        let path = await searchPath(environment)
        let directories = path.split(separator: ":").map { directory -> String in
            switch directory {
            case "~": home
            case let expanded where expanded.hasPrefix("~/"): home + "/" + expanded.dropFirst(2)
            default: String(directory)
            }
        }
        for directory in directories where FileManager.default.isExecutableFile(atPath: directory + "/" + command) {
            return directory + "/" + command
        }
        let shown = directories.joined(separator: ":")
        throw MCPClientError.commandNotFound(command, searched: shown.count > 200 ? String(shown.prefix(200)) + "…" : shown)
    }

    /// 提前问一次登录 shell:第一次拉本地 server 时不用现等
    public func prewarm(environment: [String: String] = ProcessInfo.processInfo.environment) async {
        _ = await path(inheriting: environment)
    }

    /// 给本地 server 进程用的 PATH:登录 shell 的 PATH,后面接上 app 自己的(可以当 `MCPClient.Options.searchPath` 传进去)。
    /// 登录脚本卡住(等着交互、联网)不等它:最多 5 秒,到点只用 app 自己的 PATH
    public func path(inheriting environment: [String: String]) async -> String {
        if let cached = cache.get() { return cached }
        let fromShell = (try? await withTimeout({ try await Self.shellPath(environment) }, within: .seconds(5))) ?? ""
        let inherited = environment["PATH"] ?? ""
        let path = fromShell.isEmpty ? inherited : fromShell + ":" + inherited
        cache.set(path)
        return path
    }

    func searchPath(_ environment: [String: String]) async -> String { await path(inheriting: environment) }

    private final class PathCache: @unchecked Sendable {
        private let lock = NSLock()
        private var value: String?
        func get() -> String? { lock.withLock { value } }
        func set(_ newValue: String) { lock.withLock { value = newValue } }
    }

    /// 问登录 shell 要 PATH。stdout 的阻塞读放到 GCD 的线程上,不占协作线程;外面不等了(超时、调用方被停止)
    /// 就把那个 shell 杀掉,读随之读到 EOF 收尾,不留进程也不留线程
    private static func shellPath(_ environment: [String: String]) async throws -> String {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: environment["SHELL"] ?? "/bin/zsh")
        process.arguments = ["-l", "-c", #"printf %s "$PATH""#]
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        try process.run()
        // 拉起后只取父进程这一侧的句柄(子端的系统已经关了)
        let reading = output.fileHandleForReading
        let pid = process.processIdentifier
        // Foundation 让子进程自成一组:整组杀,登录脚本里正在跑的命令(卡住的 curl、交互的程序)一起收
        let group: pid_t = getpgid(pid) == pid ? -pid : pid
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<String, Never>) in
                DispatchQueue.global(qos: .utility).async {
                    let data = reading.readDataToEndOfFile()
                    continuation.resume(returning: String(decoding: data, as: UTF8.self)
                        .trimmingCharacters(in: .whitespacesAndNewlines))
                }
            }
        } onCancel: {
            kill(group, SIGKILL)
        }
    }
}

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

    /// 连上(已经连着就沿用)并取工具清单。连不上的退避一阵再试,这次先给空;退避期间来的不试、也不重报
    func prepare() async -> [MCPToolProjection] {
        lastUsed = clock.now
        if let link = connection {
            // 进程刚退、退出的回调还没排到:不把一份用不了的清单交出去
            return link.isPeerGone ? [] : projections
        }
        if let blockedUntil, clock.now < blockedUntil { return [] }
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
            connection = connected
            projections = MCPToolProjection.all(server: server.name, tools: tools)
            failures = 0
            blockedUntil = nil
            return projections
        } catch is CancellationError {
            // 这件任务开工时被停止:不算没启动好,不退避、不报;没建完的连接收掉
            await link?.disconnect()
            return []
        } catch {
            failures += 1
            blockedUntil = clock.now + Self.backoff(after: failures)
            let tail = link?.stderrTail ?? []
            await link?.disconnect()
            await onProblem(MCPProblem(server: server.name, kind: .failedToStart,
                                       message: "没启动好(\(Self.describe(error))),\(Self.backoff(after: failures).seconds)秒后再试",
                                       stderrTail: tail))
            return []
        }
    }

    func call(toolName: String, arguments: [String: MCP.Value]) async -> ToolResult {
        lastUsed = clock.now
        guard let link = connection else {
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
        default:
            (error as? MCPError).map { "\($0)" } ?? error.localizedDescription
        }
    }
}

private extension Duration {
    /// 整秒(提示里用)
    var seconds: Int { Int(components.seconds) }
    /// 给人看的时长:满一秒说几秒,不满一秒说「不到 1 秒」
    var spoken: String { seconds >= 1 ? "\(seconds) 秒" : "不到 1 秒" }
}

// MARK: - 钟

/// 会话看时间用的钟:退避、空闲按它算。默认是系统的连续钟;测试给一只手拨的钟
public protocol SessionClock: Sendable {
    var now: ContinuousClock.Instant { get }
}

extension ContinuousClock: SessionClock {}

// MARK: - 客户端

/// MCP 客户端(ADR-0018):全部 server 的会话。只在组装根接线——agent 挂了哪些 server,就给它的工具目录加哪些 server 的工具;
/// 工具以 `mcp__<server>__<tool>` 的名字进注册表,门控照名字前缀放行(AgentCore 的规则 8),客户端不认识门控
public actor MCPClient {
    public struct Options: Sendable {
        /// 一次调用最多等多久
        public var callTimeout: Duration = .seconds(60)
        /// 空闲多久断开
        public var idleTimeout: Duration = .seconds(300)
        public var clientName = "Vela"
        public var clientVersion = "1.0"
        /// 环境变量(配置里的 `${变量}` 从这里取)
        public var environment: @Sendable () -> [String: String] = { ProcessInfo.processInfo.environment }
        /// 配置里的命令 → 可执行文件的完整路径(默认在登录 shell 的 PATH 里找)
        public var resolveExecutable: @Sendable (String, [String: String]) async throws -> String = LoginShellPath.shared.resolve
        /// 本地 server 进程的 PATH(默认:登录 shell 的 PATH 接上 app 自己的——按名字找到的 npx 再去起别的命令也找得到)
        public var searchPath: @Sendable ([String: String]) async -> String = { await LoginShellPath.shared.path(inheriting: $0) }
        public var workingDirectory: URL? = FileManager.default.homeDirectoryForCurrentUser
        /// 看时间用哪只钟(退避、空闲;测试给一只手拨的钟)
        public var clock: any SessionClock = ContinuousClock()

        public init() {}
    }

    /// 多久看一次有没有空闲的会话
    static let reapInterval: Duration = .seconds(30)

    private let connector: any MCPConnecting
    private let onProblem: (@Sendable (MCPProblem) async -> Void)?
    private let callTimeout: Duration
    private let idleTimeout: Duration
    private let clock: any SessionClock
    private var sessions: [String: MCPSession] = [:]
    private var reaper: Task<Void, Never>?
    /// 报过「没配置」的 server(同一次运行里不重复报)
    private var reportedMissing: Set<String> = []

    public init(options: Options = Options(), connector: (any MCPConnecting)? = nil,
                onProblem: (@Sendable (MCPProblem) async -> Void)? = nil) {
        let connector = connector ?? SDKConnector(
            clientName: options.clientName, clientVersion: options.clientVersion,
            environment: options.environment,
            resolveExecutable: { try await options.resolveExecutable($0, options.environment()) },
            searchPath: { await options.searchPath($0) },
            workingDirectory: options.workingDirectory,
            // 传输层的空闲超时比一次调用的时限长一点:调用卡住了由会话层按超时处理(那里的回喂才是「可能已执行」)
            requestTimeout: TimeInterval(options.callTimeout.components.seconds) + 5)
        self.connector = connector
        self.onProblem = onProblem
        callTimeout = options.callTimeout
        idleTimeout = options.idleTimeout
        clock = options.clock
    }

    /// 给一件 agent 用的工具目录入口:挂了 `servers` 这些 server。`config` 每次开工现取(mcp.json 改了下一件任务就生效)
    public nonisolated func tools(servers: [String], config: @escaping @Sendable () -> MCPConfig) -> any ToolExecuting {
        MCPMountedTools(client: self, servers: servers, config: config)
    }

    func prepare(servers: [String], config: MCPConfig) async -> [MCPToolProjection] {
        if reaper == nil { startReaper() }
        var ready: [(name: String, session: MCPSession)] = []
        for name in servers where !name.isEmpty {
            guard let server = config.server(named: name) else {
                // mcp.json 里没有它:报一次,不每个任务都报
                if reportedMissing.insert(name).inserted {
                    await onProblem?(MCPProblem(server: name, kind: .notConfigured,
                                                message: "agent 挂载了它,mcp.json 里没有这个 server"))
                }
                continue
            }
            reportedMissing.remove(name)
            ready.append((name, await session(for: server)))
        }
        // 各 server 一起连:一个启动慢的不拖住别的(退避各算各的)。挂了同一个 server 两次的只连一次
        var unique: [String: MCPSession] = [:]
        for entry in ready { unique[entry.name] = entry.session }
        let lists = await withTaskGroup(of: (String, [MCPToolProjection]).self) { group in
            for (name, session) in unique { group.addTask { (name, await session.prepare()) } }
            var lists: [(String, [MCPToolProjection])] = []
            for await list in group { lists.append(list) }
            return lists.sorted { $0.0 < $1.0 }
        }
        var seen = Set<String>()
        return lists.flatMap(\.1).filter { seen.insert($0.name).inserted }
    }

    func call(server: String, toolName: String, arguments: [String: MCP.Value]) async -> ToolResult {
        guard let session = sessions[server] else {
            return .failure("MCP server「\(server)」这次运行里没挂上")
        }
        return await session.call(toolName: toolName, arguments: arguments)
    }

    /// 同名 server 的定义换了(改了 mcp.json):旧的断开,按新定义重连
    private func session(for server: MCPServerConfig) async -> MCPSession {
        if let existing = sessions[server.name] {
            if await existing.matches(server) { return existing }
            await existing.disconnect()
        }
        let session = MCPSession(server: server, connector: connector, callTimeout: callTimeout, clock: clock,
                                 onProblem: onProblem ?? { _ in })
        sessions[server.name] = session
        return session
    }

    /// 应用退出前:全部断开(本地进程收尾)。一起断——应用退出时只等一小会
    public func shutdown() async {
        reaper?.cancel()
        reaper = nil
        let all = sessions.values
        sessions.removeAll()
        await withTaskGroup(of: Void.self) { group in
            for session in all { group.addTask { await session.disconnect() } }
        }
    }

    /// 提前问一次登录 shell 的 PATH(第一次拉本地 server 不用现等)。不动客户端自己的状态,哪里都能调
    public nonisolated func prewarm(environment: [String: String] = ProcessInfo.processInfo.environment) {
        Task.detached(priority: .utility) { await LoginShellPath.shared.prewarm(environment: environment) }
    }

    private func startReaper() {
        reaper = Task.detached(priority: .utility) { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: MCPClient.reapInterval)
                // 客户端已经没了就别再空转
                guard let self else { return }
                await self.reapIdle()
            }
        }
    }

    func reapIdle() async {
        for session in sessions.values { await session.reapIfIdle(for: idleTimeout) }
    }
}

extension MCPSession {
    /// 这条会话是不是按这份定义建的
    func matches(_ server: MCPServerConfig) -> Bool {
        self.server == server
    }
}

// MARK: - 挂载的工具目录入口

/// 挂了某些 server 的工具入口:开工时 `prepare()`(连 server、取清单),之后的目录就是这次运行用的;
/// 调用按名字找到投影,把参数转回 server 要的样子再交给客户端
public final class MCPMountedTools: ToolExecuting, @unchecked Sendable {
    private let lock = NSLock()
    private var byName: [String: MCPToolProjection] = [:]
    private let client: MCPClient
    private let servers: [String]
    private let config: @Sendable () -> MCPConfig

    init(client: MCPClient, servers: [String], config: @escaping @Sendable () -> MCPConfig) {
        self.client = client
        self.servers = servers
        self.config = config
    }

    public var specs: [ToolSpec] {
        lock.withLock { byName.values.sorted { $0.name < $1.name }.map(\.spec) }
    }

    public func prepare() async {
        let projections = await client.prepare(servers: servers, config: config())
        lock.withLock { byName = Dictionary(uniqueKeysWithValues: projections.map { ($0.name, $0) }) }
    }

    public func execute(_ call: ToolCall) async -> ToolResult {
        guard let projection = lock.withLock({ byName[call.name] }) else {
            return .failure("MCP 工具 \(call.name) 这次运行里不可用:server 没连上,或它没有这个工具")
        }
        switch projection.arguments(for: call) {
        case .failure(.invalidArguments(let reason)):
            return .failure("参数不合要求:\(reason)")
        case .success(let arguments):
            return await client.call(server: projection.server, toolName: projection.toolName, arguments: arguments)
        }
    }
}
