import Foundation

/// 插件动作(ADR-0045 第 6 条)。每个动作要放行,用户能单独选权限;名字像发送、删除这类的是高危。
/// 参数原文上卡:显示不下或带不可见字符的直接拒
public struct PluginActionRule: GateRule {
    static let prefix = "plugin-action:"

    public init() {}

    /// 这个工具名在清单里与单独选法里的键;不是插件动作名是 nil
    public static func key(for toolName: String) -> String? {
        PluginToolName.split(toolName).map { prefix + "\($0.plugin)/\($0.action)" }
    }

    /// 名字像发送、删除这类(或长得看不全):跟随权限档时每次都问
    public static func isHighRisk(toolName: String) -> Bool {
        guard let parts = PluginToolName.split(toolName) else { return true }
        return PluginToolName.isShortened(toolName) || ExternalToolCheck.isHighRisk(parts.action)
    }

    public func judge(_ call: ToolCall, in scene: GateScene) -> GateJudgement {
        guard PluginToolName.isPlugin(call.name) else { return .pass }
        guard let parts = PluginToolName.split(call.name) else { return .reject("插件动作的工具名不合规范:\(call.name)") }
        let arguments = call.arguments.prettyEncoded()
        if let refusal = ExternalToolCheck.refusal(of: arguments, subject: "插件动作") { return .reject(refusal) }
        let id = Self.prefix + "\(parts.plugin)/\(parts.action)"
        let kind = GateClass(key: id, scope: "插件「\(parts.plugin)」的「\(parts.action)」")
        let highRisk = Self.isHighRisk(toolName: call.name)
        return .ask([GateAsk(ruleID: id, kind: kind, always: highRisk ? nil : kind.always,
                             question: "让插件「\(parts.plugin)」做「\(parts.action)」?",
                             detail: "参数:\(arguments)", userChooses: true)])
    }
}
