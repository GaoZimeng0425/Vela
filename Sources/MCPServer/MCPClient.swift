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
        /// 要用户在设置里登录(没登录过,或登录失效了)
        case loginRequired = "loginRequired"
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

    /// 给 agent(模型)读的一句话:是哪个 server、出了什么事、它的工具这次用不用得了(2026-12-21,
    /// 「MCP 出了问题让主 Agent 知道」)。只说事实,不提下一步怎么做;一行,进账、任务结果都用它
    public var agentNotice: String {
        switch kind {
        case .notConfigured:
            "MCP server「\(server)」在 mcp.json 里找不到,挂载它的工具这次没挂上。"
        case .failedToStart:
            "MCP server「\(server)」\(message),挂载它的工具这次没挂上。"
        case .crashed, .timedOut:
            "MCP server「\(server)」\(message),它的工具现在用不了,要等它重新连上。"
        case .loginRequired:
            "MCP server「\(server)」\(message);它的工具在用户登录之前用不了。"
        }
    }
}

/// 最多等 `timeout` 这么久:`operation` 先完成就把它的结果给调用方,到点先到就抛 `MCPClientError.timedOut`;
/// 调用方自己被停止(CancellationError)同理。
///
/// 输掉的那一路不等:操作多半卡在不理会取消的等待上(SDK 的在途请求、握手),等它就是永远等——
/// 调用方随后会断开连接或收掉进程,让它在途的请求以错误结束。调用方被停止时也按输掉处理,
/// 不管停止落在哪一刻:进来之前就已经被停止的,操作再快也拿不到它的结果
func withTimeout<T: Sendable>(_ operation: @escaping @Sendable () async throws -> T, within timeout: Duration) async throws -> T {
    // 赛跑要等认停止的那只钩子装好才认停止,在那之前操作那一路可能抢先交回结果:机器忙的时候实测,
    // 进来之前就被停止的调用方三万次里有八千多次照样拿到了结果(2026-12-19)。所以先看一眼,被停止就不赛
    try Task.checkCancellation()
    let race = RaceFinish<T>()
    race.track(Task {
        do { race.finish(.success(try await operation())) }
        catch { race.finish(.failure(error)) }
    })
    race.track(Task {
        do { try await Task.sleep(for: timeout) } catch { return }
        race.finish(.failure(MCPClientError.timedOut))
    })
    let result = try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { race.attach($0) }
    } onCancel: {
        race.finish(.failure(CancellationError()))
    }
    // 停止恰好落在上一眼与装钩子之间、操作又先到了:调用方被停止过,结果也不要了。
    // 这一瞬只有几条指令宽,测不出来(MCPServerSessionTests 里去掉这一眼照样过);留着是为了上面那句「不管停止落在哪一刻」
    try Task.checkCancellation()
    return result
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
        /// 只给点了名的变量:配置里写了 `${变量}` 的那个 server 拿得到,别的 server 的进程环境里没有
        public var namedVariables: [String: String] = [:]
        /// 值写成 `${keychain}` 的那一格(环境变量或请求头的名字)的真值;没有为 nil
        public var storedValue: @Sendable (_ server: MCPServerConfig, _ field: String) throws -> String? = { _, _ in nil }
        /// 配置里的命令 → 可执行文件的完整路径(默认在登录 shell 的 PATH 里找)
        public var resolveExecutable: @Sendable (String, [String: String]) async throws -> String = LoginShellPath.shared.resolve
        /// 本地 server 进程的 PATH(默认:登录 shell 的 PATH 接上 app 自己的——按名字找到的 npx 再去起别的命令也找得到)
        public var searchPath: @Sendable ([String: String]) async -> String = { await LoginShellPath.shared.path(inheriting: $0) }
        public var workingDirectory: URL? = FileManager.default.homeDirectoryForCurrentUser
        /// 网页登录换来的令牌存在哪;nil = 不能登录,要登录的 server 照旧连不上
        public var loginStore: (any MCPLoginStoring)?
        /// 用户点了「登录」之后最多等多久(授权页开着、人还没点的时间都算)
        public var loginTimeout: Duration = .seconds(300)
        /// 交给 SDK 之前再改一道 OAuth 配置(测试放行本机的假授权服务)
        var tuneOAuth: @Sendable (OAuthConfiguration) -> OAuthConfiguration = { $0 }
        /// 看时间用哪只钟(退避、空闲;测试给一只手拨的钟)
        public var clock: any SessionClock = ContinuousClock()

        public init() {}
    }

    /// 多久看一次有没有空闲的会话
    static let reapInterval: Duration = .seconds(30)

    private let connector: any MCPConnecting
    /// 登录用的连接器(平时的连接测试里会换成假的,登录总是走 SDK)
    let remote: SDKConnector
    let logins: MCPLogins
    let loginTimeout: Duration
    /// 出事时报到这里(钩子的入口 `MCPClient+Hooks.swift` 也报;模块内可见)
    let onProblem: (@Sendable (MCPProblem) async -> Void)?
    private let callTimeout: Duration
    private let idleTimeout: Duration
    private let clock: any SessionClock
    var sessions: [String: MCPSession] = [:]
    var reaper: Task<Void, Never>?
    /// 报过「没配置」的 server(同一次运行里不重复报)
    var reportedMissing: Set<String> = []
    /// 重新加载过几次(会话不在时据此分辨「没挂上」与「被重新加载收掉了」)
    var reloads = 0

    public init(options: Options = Options(), connector: (any MCPConnecting)? = nil,
                onProblem: (@Sendable (MCPProblem) async -> Void)? = nil) {
        let logins = MCPLogins(store: options.loginStore, clientName: options.clientName, tune: options.tuneOAuth)
        let remote = SDKConnector(
            clientName: options.clientName, clientVersion: options.clientVersion,
            environment: options.environment,
            namedVariables: options.namedVariables,
            storedValue: options.storedValue,
            resolveExecutable: { try await options.resolveExecutable($0, options.environment()) },
            searchPath: { await options.searchPath($0) },
            workingDirectory: options.workingDirectory,
            // 传输层的空闲超时比一次调用的时限长一点:调用卡住了由会话层按超时处理(那里的回喂才是「可能已执行」)
            requestTimeout: TimeInterval(options.callTimeout.components.seconds) + 5,
            logins: logins, tuneOAuth: options.tuneOAuth)
        self.connector = connector ?? remote
        self.remote = remote
        self.logins = logins
        loginTimeout = options.loginTimeout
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

    /// `config`:会话不在时(重新加载把它收掉了)现取一次,按新定义建会话
    func call(server: String, toolName: String, arguments: [String: MCP.Value],
              config: @Sendable () -> MCPConfig) async -> ToolResult {
        if let session = sessions[server] { return await session.call(toolName: toolName, arguments: arguments) }
        guard reloads > 0 else { return .failure("MCP server「\(server)」这次运行里没挂上") }
        guard let definition = config().server(named: server) else {
            return .failure("mcp.json 里已经没有「\(server)」这个 server 了(配置重新加载过),这件任务里用不了它的工具")
        }
        if reaper == nil { startReaper() }
        return await session(for: definition).call(toolName: toolName, arguments: arguments)
    }

    /// 同名 server 的定义换了(改了 mcp.json):旧的断开,按新定义重连。钩子的入口也经它要会话(模块内可见)
    func session(for server: MCPServerConfig) async -> MCPSession {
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

    func startReaper() {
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
