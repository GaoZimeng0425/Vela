import Foundation

/// 一次非直通的门控裁决(上报给会话记录,ADR-0020;pass 不报)。一张卡问几件就记几行。
public struct GateDecision: Sendable, Equatable, Codable {
    public enum Outcome: String, Sendable, Equatable, Codable {
        /// 用户点了放行、本次一直同意(见 `session`)或始终允许(见 `always`)
        case approved
        /// 用户拒绝 / 超时
        case denied
        /// 等放行时会话被打断
        case cancelled
        /// 这场对话里同意过这一类,或与同样的那张卡共用回答
        case remembered
        /// 规则直接拒(不问用户,失败结果回喂)
        case rejected
        /// 权限档是「自动放行」:没问就过(ADR-0025)
        case autoApproved
        /// 对上了「始终允许」清单:没问就过(ADR-0025)
        case alwaysAllowed
        /// 等放行时用户说了新的话,卡撤下,没有执行
        case withdrawn
        /// 被这场对话里记住的前台拒绝挡下
        case deniedBefore
    }

    public let callID: String
    public let tool: String
    /// 触发的规则(rejected 没有规则 id;alwaysAllowed 是清单里那一条的键)
    public let ruleID: String?
    public let reason: String
    public let outcome: Outcome
    /// 等用户决定的毫秒数(只有真的弹了放行才有;几件共一张卡时只写第一行)
    public let waitMs: Int?
    /// 用户点的是「始终允许」(只有 approved 时有;ADR-0025)
    public let always: Bool?
    /// 用户点的是「本次一直同意」
    public let session: Bool?

    public init(callID: String, tool: String, ruleID: String?, reason: String, outcome: Outcome, waitMs: Int? = nil,
                always: Bool? = nil, session: Bool? = nil) {
        self.callID = callID
        self.tool = tool
        self.ruleID = ruleID
        self.reason = reason
        self.outcome = outcome
        self.waitMs = waitMs
        self.always = always
        self.session = session
    }
}

extension Duration {
    /// 整毫秒(会话记录的计时字段统一用毫秒整数)。
    public var milliseconds: Int {
        Int(components.seconds) * 1_000 + Int(components.attoseconds / 1_000_000_000_000_000)
    }
}
