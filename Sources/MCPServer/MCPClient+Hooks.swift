import AgentCore
import Foundation
import MCP

// MCP 的钩子(ADR-0028 第 12 节):规则写了哪个 server 的哪个工具当钩子,循环走到那个点时调它。
// 这里只是客户端上的两个入口——先把规则涉及的 server 连上、按规则指定的时限调一次、把回包里的文字交回去。
// 读 hooks.json、把事件载荷代入参数、挂到循环的事件实例上在组装根(`Vela/Hooks/`)。
// 不过门控:规则是用户自己写在配置里的,钩子做不了动作,只能给结论、改写、加话

/// 钩子的一次调用的结果:回包里的文字,或者失败的原因
public struct MCPHookReply: Sendable, Equatable {
    /// server 回的文字(文字内容按顺序接起来);失败为 nil
    public let text: String?
    /// 失败的原因(超时、连不上、server 报错);成功为 nil
    public let problem: String?

    public init(text: String?, problem: String?) {
        self.text = text
        self.problem = problem
    }
}

extension MCPClient {
    /// 钩子规则涉及的 server 先连一次,交回连上了的。mcp.json 里没有的报一次(同一批不重复报);
    /// 没启动好的由会话层报(带退避),这里只是不把它算进连上的
    public func connectForHooks(servers: [String], config: @Sendable () -> MCPConfig) async -> Set<String> {
        if reaper == nil { startReaper() }
        let current = config()
        var wanted: [(String, MCPSession)] = []
        for name in Set(servers) where !name.isEmpty {
            guard let server = current.server(named: name) else {
                if reportedMissing.insert(name).inserted {
                    await onProblem?(MCPProblem(server: name, kind: .notConfigured,
                                                message: "钩子规则用到了它,mcp.json 里没有这个 server"))
                }
                continue
            }
            reportedMissing.remove(name)
            wanted.append((name, await session(for: server)))
        }
        var connected: Set<String> = []
        await withTaskGroup(of: (String, Bool).self) { group in
            for (name, session) in wanted {
                group.addTask {
                    _ = await session.prepare()
                    return (name, await session.isConnected)
                }
            }
            for await (name, isUp) in group where isUp { connected.insert(name) }
        }
        return connected
    }

    /// 钩子的一次调用:没连着就先连一次(退避期间不试),然后调 `tool`,最多等 `within`。
    /// 等到 `within` 就交回失败,底层那次调用自己跑到头(会话层按它的调用时限收),结果不要了,连接不断开、别的调用照用——
    /// 前提是 `within` 比会话层的调用时限短;两样一样长时先到的是会话层,那条连接会被它断开并报一条。
    /// 被停止抛 `CancellationError`
    public func callHook(server: String, tool: String, arguments: JSONValue, within timeout: Duration,
                         config: @Sendable () -> MCPConfig) async throws -> MCPHookReply {
        // 开工前就已经被停止:先于一切(与 withTimeout 入口那一眼同一个规矩)。放在配置、参数校验后面的话,
        // 停止会被报成「mcp.json 里没有这个 server」这类失败,上游当成钩子失败去报、规则写了失败时拦下还会拦
        try Task.checkCancellation()
        guard let definition = config().server(named: server) else {
            return MCPHookReply(text: nil, problem: "mcp.json 里没有「\(server)」这个 server")
        }
        guard case .object(let fields) = arguments else {
            return MCPHookReply(text: nil, problem: "钩子的参数不是一个对象")
        }
        let named = fields.mapValues(MCPToolProjection.mcp)
        let link = await session(for: definition)
        if await !link.isConnected { _ = await link.prepare() }
        let result: ToolResult
        do {
            result = try await withTimeout({ await link.call(toolName: tool, arguments: named) }, within: timeout)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return MCPHookReply(text: nil, problem: "等了 \(timeout.spoken) 没回话")
        }
        guard result.ok else { return MCPHookReply(text: nil, problem: result.detail) }
        return MCPHookReply(text: result.detail, problem: nil)
    }
}
