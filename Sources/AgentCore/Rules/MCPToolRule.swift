import Foundation

/// MCP 工具(ADR-0018 第 5 条)。server 是外部程序,它自报的「只读」不可信,所以每个工具都要放行;
/// 按 server 加工具记,换参数不重问。工具名里带发送、删除、付款一类词的是高危,其余能「始终允许」。
/// 参数原文上卡:显示不下或带不可见字符的直接拒
public struct MCPToolRule: GateRule {
    static let prefix = "mcp-tool:"

    public init() {}

    public func judge(_ call: ToolCall, in scene: GateScene) -> GateJudgement {
        guard MCPToolName.isMCP(call.name) else { return .pass }
        guard let parts = MCPToolName.split(call.name) else { return .reject("MCP 工具名不合规范:\(call.name)") }
        let arguments = call.arguments.prettyEncoded()
        if arguments.count > ScriptCommand.maxCharacters {
            return .reject("MCP 工具的参数太长(\(arguments.count) 字,上限 \(ScriptCommand.maxCharacters)),"
                + "放行卡无法完整展示;请拆成几次调用")
        }
        // 换行都是缩进排出来的(字符串里的换行按 JSON 写成 \n 两个字符),查不可见字符时先去掉
        if GateText.hasHiddenCharactersInText(arguments.replacingOccurrences(of: "\n", with: "")) {
            return .reject("MCP 工具的参数里有不可见或双向控制字符,放行卡显示会与实际执行不一致,已拒绝")
        }
        let id = Self.prefix + "\(parts.server)/\(parts.tool)"
        // 插件的动作用同一个前缀(ADR-0045);mcp.json 里不许有 plugin_ 开头的名字
        let plugin = parts.server.hasPrefix("plugin_") ? parts.server.dropFirst("plugin_".count) : nil
        let scope = plugin.map { "插件「\($0)」的「\(parts.tool)」" } ?? "「\(parts.server)」的工具「\(parts.tool)」"
        let question = plugin.map { "让插件「\($0)」做「\(parts.tool)」?" } ?? "调用 MCP 工具「\(parts.server) / \(parts.tool)」?"
        let kind = GateClass(key: id, scope: scope)
        return .ask([GateAsk(ruleID: id, kind: kind, always: Self.isHighRisk(parts.tool) ? nil : kind.always,
                             question: question, detail: "参数:\(arguments)")])
    }

    private static let highRiskWords: Set<String> = [
        "send", "post", "publish", "delete", "remove", "pay", "purchase", "transfer", "checkout",
    ]

    /// 工具名按 `_`、`-`、驼峰拆词
    static func isHighRisk(_ tool: String) -> Bool {
        let spaced = tool.replacingOccurrences(of: #"([a-z0-9])([A-Z])"#, with: "$1 $2", options: .regularExpression)
            .replacingOccurrences(of: #"([A-Z]+)([A-Z][a-z])"#, with: "$1 $2", options: .regularExpression)
        return spaced.lowercased().split { !$0.isLetter }.contains { highRiskWords.contains(String($0)) }
    }
}
