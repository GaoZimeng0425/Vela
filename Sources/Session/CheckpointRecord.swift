import Foundation
import AgentCore

/// 一条检查点入账了(ADR-0024 4.8 第 6 条第 3 项):主 Agent 的运行器交给组装根,由它留一份进记忆(4.9 第 2 条)。
/// Session 不认识记忆,只交出存档要的几样:出处(会话记录段 + 账序号)、原文、时刻。
public struct CheckpointRecord: Sendable, Equatable {
    /// 检查点那一行实际落进的会话记录段;没有会话记录时为 nil。注意:为 nil 时记忆按 (nil, 账序号) 查重,而没有会话记录时
    /// 账序号每次启动从头编,新的检查点可能被当成已存过而不写——生产环境总有会话记录,只影响测试或异常配置
    public let journalID: String?
    /// 检查点条目的账序号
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

    /// 「压缩入账」里的检查点:压缩口追加的、带留底引用的 user 替换条目。瘦身短版(只盖一条、不带留底)不算
    static func checkpoint(in event: CompactionAppended) -> (seq: Int, text: String)? {
        guard case .item(.user(let text), .replace(_, _, _, let summarySeq)) = event.entry.kind, summarySeq != nil else { return nil }
        return (event.entry.seq, text)
    }
}

extension MainAgentRunner {
    /// 检查点已交给记录端:按记录端此刻的段 id 报给组装根(记录端处理完这条之后才取,换段已经发生)。
    /// 这个挂钩注册在会话记录之后(ADR-0028:注册的先后就是收到的先后),调到这里时记录端已经处理完这条
    func reportCheckpoint(_ event: CompactionAppended) {
        guard let onCheckpointRecorded, let checkpoint = CheckpointRecord.checkpoint(in: event) else { return }
        let record = CheckpointRecord(journalID: recorderRelay.sessionID, ledgerSeq: checkpoint.seq, text: checkpoint.text,
                                      recordedAt: Date())
        // 手动压缩写盘期间先扣下,写盘成功才报(段 id 此刻就取,换段已经发生)
        if heldCheckpoints != nil { heldCheckpoints?.append(record) } else { onCheckpointRecorded(record) }
    }
}
