import Foundation

/// 主 Agent 写系统日历的三个工具(ADR-0055 第 9 条):建、改、取消。建与改跟随权限档——标准档弹审批卡,自动放行档不问,
/// 都能「始终允许」;取消每次都问,卡上没有「始终允许」(删的是用户的日程,工具只留一句怎么恢复)。
/// 三个动作各记一类;参数原文上卡,显示不下或带不可见字符的直接拒
public struct CalendarWriteRule: GateRule {
    public static let prefix = "calendar-write:"
    /// 重复日程里某一次的编号长这样:`<系统编号>#at=<那一次原定时刻的秒数>`
    public static let occurrenceMarker = "#at="

    /// 三个动作:工具名以这里为准(`MainAgentToolName` 引用它)
    public enum Action: String, CaseIterable, Sendable {
        case add = "calendar_add"
        case update = "calendar_update"
        case cancel = "calendar_cancel"

        /// 给人看的名字,也是「始终允许」清单里的对象
        public var label: String {
            switch self {
            case .add: "建日程"
            case .update: "改日程"
            case .cancel: "取消日程"
            }
        }

        func question(oneOccurrence: Bool) -> String {
            switch self {
            case .add: "往系统日历里建这条日程?"
            case .update: oneOccurrence ? "改重复日程里的这一次?" : "改这条日程?"
            case .cancel: oneOccurrence ? "取消重复日程里的这一次?" : "取消这条日程?"
            }
        }
    }

    public init() {}

    public func judge(_ call: ToolCall, in scene: GateScene) -> GateJudgement {
        guard let action = Action(rawValue: call.name) else { return .pass }
        let arguments = call.arguments.prettyEncoded()
        if let refusal = ExternalToolCheck.refusal(of: arguments, subject: "日程的参数") { return .reject(refusal) }
        let kind = GateClass(key: Self.prefix + action.label, scope: action.label)
        return .ask([GateAsk(ruleID: kind.key, kind: kind, always: action == .cancel ? nil : kind.always,
                             question: action.question(oneOccurrence: call.string("id")?.contains(Self.occurrenceMarker) == true),
                             detail: "参数:\(arguments)")])
    }
}
