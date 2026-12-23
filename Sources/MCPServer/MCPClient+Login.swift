import AgentCore
import Foundation

// 网页登录给设置页的三个入口(ADR-0018)。agent 用工具不走这里:它碰上要登录的,只会得到一句「要用户登录」

extension MCPClient {
    public func loginState(of server: MCPServerConfig) async -> MCPLoginState {
        await logins.keeper(for: server)?.state ?? .notNeeded
    }

    /// 用户点了「登录」:开浏览器(open)授权,成了把令牌存好、让这个 server 重连。取消就是取消调用它的那个任务
    public func logIn(to server: MCPServerConfig, open: @escaping @Sendable (URL) async -> Bool) async throws(MCPLoginError) {
        guard let keeper = logins.keeper(for: server) else { throw .notAsked }
        do {
            try await keeper.put(try await remote.logIn(to: server, keeper: keeper, open: open, within: loginTimeout))
        } catch { throw MCPLoginError(error) }
        reconnect(server.name)
    }

    /// 退出登录:删掉存着的令牌,断开这个 server
    public func logOut(of server: MCPServerConfig) async throws(MCPLoginError) {
        do { try await logins.keeper(for: server)?.clear() } catch { throw .failed("钥匙串里那一条没删掉:\(error.localizedDescription)") }
        reconnect(server.name)
    }

    /// 换下这个 server 的会话,之后用到再连(做法同 reconnectAll);在途的调用等它做完
    private func reconnect(_ name: String) {
        guard let old = sessions.removeValue(forKey: name) else { return }
        reloads += 1
        Task.detached { await old.retire() }
    }

    /// 目录里没有的 MCP 工具,是不是因为它的 server 等着登录;是就说清楚
    func loginNotice(forTool name: String) async -> String? {
        guard let server = MCPToolName.split(name)?.server, let problem = await sessions[server]?.loginProblem else { return nil }
        return "MCP server「\(server)」\(problem.agentText)"
    }
}
