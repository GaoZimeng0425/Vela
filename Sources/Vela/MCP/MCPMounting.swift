import AgentCore
import Foundation
import MCPServer
import Session

/// 组装根里 MCP 这一路的接线(ADR-0018):客户端、mcp.json 的读取、给每件 agent 配工具目录、问题怎么告诉用户、退出前收尾。
/// 只有这里认识 MCPServer——Session 与 AgentCore 不认识它(ADR-0022 第 6 条)
final class MCPMounting: @unchecked Sendable {
    let client: MCPClient
    /// 报上来的问题去哪(见 `ProblemSink`)
    private let sink: ProblemSink
    private let loader: MCPConfigLoader
    private let notice: @Sendable (String) -> Void
    /// 挂上来的 MCP 工具外面再套什么(装配根给:引用换真值)。放在这里:开工、/reload 重建工具目录都经 `tools(for:local:)`
    private let wrapping: @Sendable (any ToolExecuting) -> any ToolExecuting
    /// 写成 `${keychain}` 的那几格去哪取、存(ADR-0040);nil = 没接钥匙串(测试)
    private let secrets: ConfigSecrets?
    /// 用户点了「登录」时打开授权页;只有 `logIn` 会调
    private let openLoginPage: @Sendable (URL) async -> Bool
    private let lock = NSLock()
    /// 上次报过的 mcp.json 问题(同一批不重复报)
    private var reportedConfigProblems: [String] = []
    /// 「始终允许」清单在哪:读到的定义同记着的指纹对不上就撤(见 `guardConsent`)
    private var permissions: PermissionState?

    /// `notice`:一条给人看的说明。MCP server 出事时调(server 没启动好、退出、调用超时、配置里没有它),同类节流由调用方做;
    /// stderr 的最后几行只记日志。`namedVariables`:mcp.json 里写了 `${变量}` 才给的(模型 key 走这里,不进 server 继承的环境)
    init(configURL: URL, namedVariables: [String: String] = [:], secrets: ConfigSecrets? = nil,
         openLoginPage: @escaping @Sendable (URL) async -> Bool = { _ in false },
         tuning: (inout MCPClient.Options) -> Void = { _ in },
         wrapping: @escaping @Sendable (any ToolExecuting) -> any ToolExecuting = { $0 },
         notice: @escaping @Sendable (String) -> Void) {
        let sink = ProblemSink()
        self.sink = sink
        loader = MCPConfigLoader(url: configURL)
        self.notice = notice
        self.wrapping = wrapping
        self.secrets = secrets
        self.openLoginPage = openLoginPage
        var options = MCPClient.Options()
        options.namedVariables = namedVariables
        options.storedValue = { server, field in try secrets?.value(server.slot(field)) }
        options.loginStore = secrets.map(MCPLoginVault.init)
        tuning(&options)
        client = MCPClient(options: options, onProblem: { problem in
            DebugLog.write("MCP server「\(problem.server)」出问题(\(problem.kind.rawValue)):\(problem.message)")
            for line in problem.stderrTail { DebugLog.write("  stderr| \(line)") }
            // 等着登录的只提示用户一次:每件任务开工都会再碰上一回。agent 那边照样每次都给
            if problem.kind != .loginRequired || sink.isFirstLoginNotice(for: problem.server) {
                notice("MCP server「\(problem.server)」\(problem.message)")
            }
            // 给 agent 的事实也记下、送去(主 Agent 在跑的插队格、干活 Agent 池;ADR-0018,2026-12-21)
            sink.forward(problem)
        })
        // 设置页写到一半被杀留下的临时文件里有密钥,启动时清掉(同入口配置的做法)
        RegularFile.removeLeftovers(of: configURL)
        // 启动时读一次:配置文件的错不等第一件任务就报出来。配置里有按名字写的本地命令(npx、uvx 这类),
        // 顺手提前问一次登录 shell 要 PATH:第一次拉它时不用现等
        let configured = loadConfig()
        if configured.servers.contains(where: Self.needsShellPath) { client.prewarm() }
    }

    /// 组装根接上清单:现读一遍对一次(退出后改过的在这里撤),之后每次读到都对
    func guardConsent(_ permissions: PermissionState) {
        lock.withLock { self.permissions = permissions }
        _ = load()
    }

    /// 比对只这一处,开工现读与 /reload 共用。文件有错时手里是上一份(启动时是空的),不拿它撤
    private func reconcile(_ load: MCPConfigLoad) {
        guard load.origin != .previous, let permissions = lock.withLock({ permissions }) else { return }
        _ = ConsentDefinitions.reconcile(servers: load.config.servers, in: permissions)
    }

    /// 这段时间里这些 server 报过的问题(给 agent 的事实;任务收尾时取,带进结果)
    func problems(since: Date, servers: [String]) -> [MCPProblem] {
        sink.problems(since: since, servers: servers)
    }

    /// 记一条问题(测试直接塞;平时客户端的回调记)
    func record(_ problem: MCPProblem, at: Date = Date()) {
        sink.record(problem, at: at)
    }

    /// 出了问题让该知道的 agent 知道(组装根接:主 Agent 与干活 Agent 池的路由)
    var onAgentProblem: (@Sendable (MCPProblem) -> Void)? {
        get { sink.onAgentProblem }
        set { sink.onAgentProblem = newValue }
    }

    /// 这台 server 的命令要不要去登录 shell 的 PATH 里找(按名字写的才要;带路径的直接用)
    private static func needsShellPath(_ server: MCPServerConfig) -> Bool {
        if case .stdio(let command, _, _) = server.transport { return !command.contains("/") }
        return false
    }

    /// 这件 agent 的工具目录:没挂 server 就是内建的那份;挂了就在后面接上它的 MCP 工具(名字 `mcp__<server>__<tool>`;
    /// 开工时现读 mcp.json、按需拉起 server,ADR-0018 第 2 条)
    func tools(for profile: AgentProfile, local: any ToolExecuting) -> any ToolExecuting {
        guard !profile.mcpServers.isEmpty else { return local }
        let mounted = client.tools(servers: profile.mcpServers, config: { [self] in loadConfig() })
        return CombinedTools([local, wrapping(mounted)])
    }

    /// 重新加载的结果(/reload 的摘要用)
    struct ReloadReport: Equatable {
        /// mcp.json 里现在生效的 server 数
        let configured: Int
        /// 断开了几个连着的
        let disconnected: Int
        /// mcp.json 没采用时的问题(沿用上一份有效的定义)
        let problems: [String]
    }

    /// 运行中重新加载(ADR-0031):现读 mcp.json,断开全部已开的 server,之后用到按新配置重新拉起。
    /// 在途的调用等它做完再断(见 MCPClient.reconnectAll),这里不等
    func reload() async -> ReloadReport {
        let before = lock.withLock { permissions }?.definitions ?? [:]
        let load = loader.reload()
        let problems = load.origin == .previous ? load.problems : []
        problems.forEach { DebugLog.write("MCP 配置:\($0)") }
        // 摘要里已经说了:同一批问题下一件任务开工时不再弹一次
        lock.withLock { reportedConfigProblems = problems }
        reconcile(load) // 断开要等在途的调用:撤同意不等它
        let reconnection = await client.reconnectAll()
        if load.config.servers.contains(where: Self.needsShellPath) { client.prewarm() }
        reconcile(load)
        // 重连当口对旧 server 点的也一起撤
        if let permissions = lock.withLock({ permissions }) {
            let after = permissions.definitions
            before.filter { after[$0.key] != $0.value }.keys.forEach { permissions.forgetAlways(prefix: $0) }
        }
        return ReloadReport(configured: load.config.servers.count, disconnected: reconnection.disconnected, problems: problems)
    }

    /// 应用退出时(主线程上):断开全部 server(本地进程收掉),最多等 `timeout`。
    /// 没等到也不要紧:app 一退,本地 server 的 stdin 就关了,多半自己退
    @MainActor
    @discardableResult
    func stopForExit(timeout: TimeInterval = 2) -> Bool {
        let done = DispatchSemaphore(value: 0)
        let client = client
        Task.detached {
            await client.shutdown()
            done.signal()
        }
        return done.wait(timeout: .now() + timeout) == .success
    }

    /// 现读 mcp.json;有错合成一条提示,全文记日志(同一批问题只报一次,修好了下次再坏重新报)。
    /// MCP 的钩子也经它取配置(`HookMounting`):同一个客户端、同一份 mcp.json
    func loadConfig() -> MCPConfig { load().config }

    /// 现读 mcp.json,带回整份结果(设置页打开、保存后对一遍用,ADR-0038);提示的做法同 `loadConfig`
    func load() -> MCPConfigLoad {
        let load = loader.reload()
        reconcile(load)
        guard load.origin == .previous else {
            lock.withLock { reportedConfigProblems = [] }
            return load
        }
        let fresh: Bool = lock.withLock {
            defer { reportedConfigProblems = load.problems }
            return reportedConfigProblems != load.problems
        }
        guard fresh else { return load }
        load.problems.forEach { DebugLog.write("MCP 配置:\($0)") }
        let rest = load.problems.count > 1 ? "(另有 \(load.problems.count - 1) 处,见日志)" : ""
        notice("\(loader.fileName) 没有采用,沿用上一份有效的定义(启动时即「没有 server」):\(load.problems[0])\(rest)")
        return load
    }

    /// 设置页保存(ADR-0038):写文件,再按 /reload 的做法重读、断开已开的 server(之后用到按新配置重新拉起)。
    /// 写成了回读进来的结果;没写成带回原因,文件没动。
    /// `storing`:这几个 server 里还是明文的密钥先存进钥匙串,文件里只写记号;别的 server 的不动,那要用户自己点
    func save(_ config: MCPConfig, storing names: Set<String> = []) async -> Result<MCPConfigLoad, ConfigFileSaveError> {
        let dropped = loader.current.keptSlots.subtracting(config.keptSlots)
        if case .failure(let failure) = write(config, storing: names) { return .failure(failure) }
        _ = await reload()
        let load = load()
        // 配置里已经没有的那几格,钥匙串里也不留;按读回来的算
        if load.origin != .previous { secrets?.forget(dropped.subtracting(load.config.keptSlots)) }
        return .success(load)
    }

    /// 用户点了「存进钥匙串」:现读文件,把明文的都搬进去。文件没采用就不搬——那时手里是上一份,写回去会盖掉用户手改的
    func storeSecrets() async -> Result<MCPConfigLoad, ConfigFileSaveError> {
        let load = load()
        guard load.origin == .file else {
            return .failure(.refused(["\(loader.fileName) 有错、没有采用,先改好再存:"] + load.problems))
        }
        return await save(load.config, storing: Set(load.config.servers.map(\.name)))
    }

    // MARK: - 网页登录(ADR-0018)

    /// 现在生效的每个 server 登录了没有
    func loginStates() async -> [String: MCPLoginState] {
        var states: [String: MCPLoginState] = [:]
        for server in loader.current.servers { states[server.name] = await client.loginState(of: server) }
        return states
    }

    /// 用户在设置里点了「登录」:只有这里会开浏览器。取消就是取消调用它的那个任务
    func logIn(_ name: String) async -> Result<Void, MCPLoginError> {
        guard let server = loader.current.server(named: name) else { return .failure(.failed("mcp.json 里没有「\(name)」")) }
        do { try await client.logIn(to: server, open: openLoginPage) } catch { return .failure(error) }
        // 人在授权页上的这几分钟里,server 可能被删了、换了地址:刚存的那条没人用,不留
        guard loadConfig().server(named: name)?.loginSlot == server.loginSlot else {
            secrets?.forget(Set([server.loginSlot].compactMap(\.self)))
            return .failure(.failed("登录期间 mcp.json 里「\(name)」的地址变了,没有采用"))
        }
        sink.resetLoginNotice(for: name)
        return .success(())
    }

    /// 退出登录:钥匙串里那一条删掉,连着的断开
    func logOut(_ name: String) async -> Result<Void, MCPLoginError> {
        guard let server = loader.current.server(named: name) else { return .success(()) }
        do { try await client.logOut(of: server) } catch { return .failure(error) }
        sink.resetLoginNotice(for: name)
        return .success(())
    }

    /// 有 server 等着登录了(设置页据此刷新)
    var onLoginRequired: (@Sendable () -> Void)? {
        get { sink.onLoginRequired }
        set { sink.onLoginRequired = newValue }
    }

    private func write(_ config: MCPConfig, storing names: Set<String>) -> Result<Void, ConfigFileSaveError> {
        func put(_ config: MCPConfig) -> Result<Void, ConfigFileSaveError> {
            do { return .success(try loader.save(config)) } catch let failure { return .failure(failure) }
        }
        let values = config.plaintextSecrets(of: names)
        guard let secrets, !values.isEmpty else { return put(config) }
        return secrets.storing(values) { put(config.marking(values.keys)) }
    }
}

/// 报上来的 MCP 问题的一份近期记录,外加「让该知道的 agent 知道」的一个出口(2026-12-21):
/// 客户端要它在 init 里就交出回调,而 mounting 自己那时还没建好,所以拆成这个先建的小盒子。
/// 任务收尾时从记录里取这段时间的问题带进结果;出口由组装根接(主 Agent 与干活 Agent 池)
final class ProblemSink: @unchecked Sendable {
    private let lock = NSLock()
    /// 近来报过的,带时刻
    private var recent: [(problem: MCPProblem, at: Date)] = []
    /// 给该知道的 agent 送(调用在客户端的回调线程上,接线方自己跳回主线程)。
    /// 写发生在装配时、读在回调线程:与 recent 同一把锁,取出来在锁外调
    private var agentProblemHandler: (@Sendable (MCPProblem) -> Void)?

    /// 出了问题让该知道的 agent 知道(组装根接:主 Agent 与干活 Agent 池的路由)
    var onAgentProblem: (@Sendable (MCPProblem) -> Void)? {
        get { lock.withLock { agentProblemHandler } }
        set { lock.withLock { agentProblemHandler = newValue } }
    }

    /// 提示过用户要登录的 server
    private var loginNotices: Set<String> = []
    private var loginHandler: (@Sendable () -> Void)?

    var onLoginRequired: (@Sendable () -> Void)? {
        get { lock.withLock { loginHandler } }
        set { lock.withLock { loginHandler = newValue } }
    }

    func isFirstLoginNotice(for server: String) -> Bool { lock.withLock { loginNotices.insert(server).inserted } }

    /// 用户登录或退出过了:下次再要登录是新的一回
    func resetLoginNotice(for server: String) { lock.withLock { _ = loginNotices.remove(server) } }

    /// 问题记多久、最多记几条:任务结果只带这段时间里的,更早的当成以前的事
    static let memory: TimeInterval = 900
    static let capacity = 20

    func record(_ problem: MCPProblem, at: Date = Date()) {
        lock.withLock {
            recent.append((problem, at))
            let cutoff = at.addingTimeInterval(-Self.memory)
            recent = Array(recent.filter { $0.at > cutoff }.suffix(Self.capacity))
        }
    }

    /// 这段时间里这些 server 报过的问题:每对 server、同类留最新一条,按时刻先后
    func problems(since: Date, servers: [String]) -> [MCPProblem] {
        let entries: [(problem: MCPProblem, at: Date)] = lock.withLock {
            recent.filter { $0.at >= since && servers.contains($0.problem.server) }
        }
        var latest: [String: (problem: MCPProblem, at: Date)] = [:]
        for entry in entries {
            let key = "\(entry.problem.server):\(entry.problem.kind.rawValue)"
            if let kept = latest[key], kept.at > entry.at { continue }
            latest[key] = entry
        }
        return latest.values.sorted { $0.at < $1.at }.map(\.problem)
    }

    /// 记下并送出去:出口的调用在锁外(接线方那边可能要跳线程、做主线程上的活)
    func forward(_ problem: MCPProblem) {
        record(problem)
        lock.withLock { agentProblemHandler }?(problem)
        if problem.kind == .loginRequired { onLoginRequired?() }
    }
}
