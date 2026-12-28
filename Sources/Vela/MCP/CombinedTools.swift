import AgentCore

/// 几份工具目录接成一份:agent 挂了 MCP server 时,内建工具后面接上它的 MCP 工具(组装根接线用,ADR-0018 第 3 条)。
/// 开工时挨个让它们就绪;名字撞了的取排在前面的那份
struct CombinedTools: ToolExecuting {
    private let parts: [any ToolExecuting]

    init(_ parts: [any ToolExecuting]) {
        self.parts = parts
    }

    var specs: [ToolSpec] {
        var seen: Set<String> = []
        return parts.flatMap { $0.specs.filter { seen.insert($0.name).inserted } }
    }

    func prepare() async {
        for part in parts { await part.prepare() }
    }

    func refusalBeforeGate(_ call: ToolCall) async -> ToolResult? {
        guard let owner = parts.first(where: { $0.specs.contains { $0.name == call.name } }) else { return nil }
        return await owner.refusalBeforeGate(call)
    }

    func execute(_ call: ToolCall) async throws -> ToolResult {
        for part in parts where part.specs.contains(where: { $0.name == call.name }) {
            return try await part.execute(call)
        }
        // MCP 工具可能是这次没挂上(server 等着登录):MCP 那一份排在最后,由它说原因
        if MCPToolName.isMCP(call.name), let mounted = parts.last { return try await mounted.execute(call) }
        return .failure("未知工具:\(call.name)")
    }
}
