import Foundation

/// MCP 工具(ADR-0018 第 5 条)。server 是外部程序,它自报的「只读」不可信,所以每个工具都要放行;
/// 按 server 加工具记,换参数不重问。工具名里带发送、删除、付款一类词的是高危,其余能「始终允许」。
/// 参数原文上卡:显示不下或带不可见字符的直接拒
public struct MCPToolRule: GateRule {
    static let prefix = "mcp-tool:"

    public init() {}

    /// 这个工具名在清单里与单独选法里的键;不是 MCP 工具名是 nil
    public static func key(for toolName: String) -> String? {
        MCPToolName.split(toolName).map { prefix + "\($0.server)/\($0.tool)" }
    }

    /// 名字像发送、删除这类(或长得看不全):跟随权限档时每次都问
    public static func isHighRisk(toolName: String) -> Bool {
        guard let parts = MCPToolName.split(toolName) else { return true }
        return MCPToolName.isShortened(toolName) || isHighRisk(parts.tool)
    }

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
        let highRisk = Self.isHighRisk(toolName: call.name)
        return .ask([GateAsk(ruleID: id, kind: kind, always: highRisk ? nil : kind.always,
                             question: question, detail: "参数:\(arguments)", userChooses: plugin != nil)])
    }

    /// 与 `DangerWords` 对齐,再加改远端、花钱、执行一类。按词头认:`sendmessage`、`deletefile` 这类不分词的也算
    private static let highRiskWords: [String] = [
        "send", "post", "publish", "delete", "remove", "pay", "purchase", "transfer", "checkout", "reply", "forward",
        "submit", "drop", "destroy", "erase", "purge", "trash", "truncate", "uninstall", "merge", "push", "buy",
        "order", "refund", "charge", "subscribe", "unsubscribe", "discard", "execute",
    ]

    /// 以上面的词开头、意思无关的
    private static let lookalikes: Set<String> = ["postgres", "postgresql", "postal", "payload", "dropdown"]

    /// 第一个词是这些的只是在查;带 `and` 的是查完还要做别的(`find_one_and_delete`),不算
    private static let readingVerbs: Set<String> = [
        "get", "list", "read", "search", "find", "fetch", "describe", "count",
    ]

    /// 工具名按 `_`、`-`、驼峰拆词
    static func isHighRisk(_ tool: String) -> Bool {
        let spaced = tool.replacingOccurrences(of: #"([a-z0-9])([A-Z])"#, with: "$1 $2", options: .regularExpression)
            .replacingOccurrences(of: #"([A-Z]+)([A-Z][a-z])"#, with: "$1 $2", options: .regularExpression)
        let words = spaced.lowercased().split { !$0.isLetter }.map(String.init)
        if let first = words.first, readingVerbs.contains(first), !words.contains("and") { return false }
        return words.contains { word in !lookalikes.contains(word) && highRiskWords.contains(where: word.hasPrefix) }
    }
}
