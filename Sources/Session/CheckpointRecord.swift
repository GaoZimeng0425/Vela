import AgentCore
import Foundation

/// 一条检查点入账了(ADR-0024 4.8 第 6 条第 3 项):主 Agent 的运行器交给组装根,由它留一份进记忆(4.9 第 2 条)。
/// Session 不认识记忆,只交出存档要的几样:出处(会话记录段 + 账序号)、原文、时刻。
public struct CheckpointRecord: Sendable, Equatable {
    /// 检查点所在的那场对话(会话 id);不落盘时为 nil
    public let journalID: String?
    /// 检查点那条事件的序号
    public let ledgerSeq: Int
    /// 检查点条目的原文(八段)
    public let text: String
    /// 入账时刻
    public let recordedAt: Date

    public init(journalID: String?, ledgerSeq: Int, text: String, recordedAt: Date) {
        self.journalID = journalID
        self.ledgerSeq = ledgerSeq
        self.text = text
        self.recordedAt = recordedAt
    }
}
