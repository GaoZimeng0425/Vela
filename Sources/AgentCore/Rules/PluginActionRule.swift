import Foundation

/// 插件动作(ADR-0045 第 6 条)。只管 `send_event`,从它的 `event` 参数认动作;认不出的直接拒,不落到放行。
/// 每个动作要放行,用户能单独选权限;名字像发送、删除这类的是高危。参数原文上卡:显示不下或带不可见字符的直接拒
public struct PluginActionRule: GateRule {
    public static let prefix = "plugin-action:"

    public init() {}

    /// 这个动作在清单里与单独选法里的键
    public static func key(plugin: String, action: String) -> String {
        prefix + "\(plugin)/\(action)"
    }

    /// 名字像发送、删除这类:跟随权限档时每次都问
    public static func isHighRisk(action: String) -> Bool {
        ExternalToolCheck.isHighRisk(action)
    }

    public func judge(_ call: ToolCall, in scene: GateScene) -> GateJudgement {
        guard call.name == EventTools.send else { return .pass }
        guard let event = PluginEvent(call: call) else { return .reject("认不出要发的事件:event 要写成「插件.动作」") }
        let arguments: String
        switch PluginEvent.arguments(of: call) {
        case .success(let object): arguments = object.prettyEncoded()
        case .failure(let problem): return .reject("\(event.name):\(problem.reason)")
        }
        if let refusal = ExternalToolCheck.refusal(of: arguments, subject: "插件动作") { return .reject(refusal) }
        let id = Self.key(plugin: event.plugin, action: event.action)
        let kind = GateClass(key: id, scope: "插件「\(event.plugin)」的「\(event.action)」")
        return .ask([GateAsk(ruleID: id, kind: kind, always: Self.isHighRisk(action: event.action) ? nil : kind.always,
                             question: "让插件「\(event.plugin)」做「\(event.action)」?",
                             detail: "参数:\(arguments)", userChooses: true)])
    }
}
