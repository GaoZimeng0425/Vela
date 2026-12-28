import Foundation

/// MCP 工具(ADR-0018 第 5 条)。server 是外部程序,它自报的「只读」不可信,所以每个工具都要放行;
/// 按 server 加工具记,换参数不重问。工具名里带发送、删除、付款一类词的是高危,其余能「始终允许」。
/// 参数原文上卡:显示不下或带不可见字符的直接拒
public struct MCPToolRule: GateRule {
    static let prefix = "mcp-tool:"

    public init() {}

    /// 名字像发送、删除这类(或长得看不全):跟随权限档时每次都问
    static func isHighRisk(toolName: String) -> Bool {
        guard let parts = MCPToolName.split(toolName) else { return true }
        return MCPToolName.isShortened(toolName) || ExternalToolCheck.isHighRisk(parts.tool)
    }

    public func judge(_ call: ToolCall, in scene: GateScene) -> GateJudgement {
        guard MCPToolName.isMCP(call.name) else { return .pass }
        guard let parts = MCPToolName.split(call.name) else { return .reject("MCP 工具名不合规范:\(call.name)") }
        let arguments = call.arguments.prettyEncoded()
        if let refusal = ExternalToolCheck.refusal(of: arguments, subject: "MCP 工具") { return .reject(refusal) }
        let id = Self.prefix + "\(parts.server)/\(parts.tool)"
        let kind = GateClass(key: id, scope: "「\(parts.server)」的工具「\(parts.tool)」")
        let highRisk = Self.isHighRisk(toolName: call.name)
        return .ask([GateAsk(ruleID: id, kind: kind, always: highRisk ? nil : kind.always,
                             question: "调用 MCP 工具「\(parts.server) / \(parts.tool)」?", detail: "参数:\(arguments)")])
    }
}
