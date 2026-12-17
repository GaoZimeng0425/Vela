import Foundation

/// 一次重新加载(/reload)对 MCP 做了什么
public struct MCPReconnection: Sendable {
    /// 断开了几个连着的 server
    public let disconnected: Int
    /// 旧会话全部收完(在途调用做完、进程收掉)时结束;调用方一般不等它
    public let drained: Task<Void, Never>
}

extension MCPClient {
    /// 运行中重新加载(ADR-0031):全部会话换下,之后用到按当时的 mcp.json 重新拉起(仍是 ADR-0018 的「用到才连」,
    /// 不立即全部拉起——没有 agent 用到的 server 不该因为重新加载就跑起来)。
    ///
    /// 换下的旧会话:不再接新调用;在途调用等它交回结果再断开(每次调用本来就有时限,等不了太久)。
    /// 已经开工、还在跑的任务,它的工具目录指着的是 server 名:下次调用按新配置现建会话、现连,
    /// 配置里没了这个 server 的,回一条说清楚的失败
    public func reconnectAll() async -> MCPReconnection {
        let old = Array(sessions.values)
        sessions.removeAll()
        reportedMissing.removeAll()
        reloads += 1
        var connected = 0
        for session in old where await session.isConnected { connected += 1 }
        let drained = Task.detached {
            await withTaskGroup(of: Void.self) { group in
                for session in old { group.addTask { await session.retire() } }
            }
        }
        return MCPReconnection(disconnected: connected, drained: drained)
    }
}
