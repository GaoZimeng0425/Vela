import AgentCore
import Foundation
import MCP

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
            let waiting = await client.loginNotice(forTool: call.name)
            return .failure(waiting ?? "MCP 工具 \(call.name) 这次运行里不可用:server 没连上,或它没有这个工具")
        }
        switch projection.arguments(for: call) {
        case .failure(.invalidArguments(let reason)):
            return .failure("参数不合要求:\(reason)")
        case .success(let arguments):
            return await client.call(server: projection.server, toolName: projection.toolName, arguments: arguments, config: config)
        }
    }
}
