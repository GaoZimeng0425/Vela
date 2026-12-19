import AgentCore
import Foundation
import MCPServer
import Session

/// 组装根里 MCP 这一路的接线(ADR-0018):客户端、mcp.json 的读取、给每件 agent 配工具目录、问题怎么告诉用户、退出前收尾。
/// 只有这里认识 MCPServer——Session 与 AgentCore 不认识它(ADR-0022 第 6 条)
final class MCPMounting: @unchecked Sendable {
    let client: MCPClient
    private let loader: MCPConfigLoader
    private let notice: @Sendable (String) -> Void
    private let lock = NSLock()
    /// 上次报过的 mcp.json 问题(同一批不重复报)
    private var reportedConfigProblems: [String] = []

    /// `notice`:一条给人看的说明。MCP server 出事时调(server 没启动好、退出、调用超时、配置里没有它),同类节流由调用方做;
    /// stderr 的最后几行只记日志
    init(configURL: URL, notice: @escaping @Sendable (String) -> Void) {
        loader = MCPConfigLoader(url: configURL)
        self.notice = notice
        client = MCPClient(onProblem: { problem in
            DebugLog.write("MCP server「\(problem.server)」出问题(\(problem.kind.rawValue)):\(problem.message)")
            for line in problem.stderrTail { DebugLog.write("  stderr| \(line)") }
            notice("MCP server「\(problem.server)」\(problem.message)")
        })
        // 设置页写到一半被杀留下的临时文件里有密钥,启动时清掉(同入口配置的做法)
        RegularFile.removeLeftovers(of: configURL)
        // 启动时读一次:配置文件的错不等第一件任务就报出来。配置里有按名字写的本地命令(npx、uvx 这类),
        // 顺手提前问一次登录 shell 要 PATH:第一次拉它时不用现等
        let configured = loadConfig()
        if configured.servers.contains(where: Self.needsShellPath) { client.prewarm() }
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
        return CombinedTools([local, mounted])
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
        let load = loader.reload()
        let problems = load.origin == .previous ? load.problems : []
        problems.forEach { DebugLog.write("MCP 配置:\($0)") }
        // 摘要里已经说了:同一批问题下一件任务开工时不再弹一次
        lock.withLock { reportedConfigProblems = problems }
        let reconnection = await client.reconnectAll()
        if load.config.servers.contains(where: Self.needsShellPath) { client.prewarm() }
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
    /// 写成了回读进来的结果;没写成带回原因,文件没动
    func save(_ config: MCPConfig) async -> Result<MCPConfigLoad, ConfigFileSaveError> {
        do {
            try loader.save(config)
        } catch let failure {
            return .failure(failure)
        }
        _ = await reload()
        return .success(load())
    }
}
