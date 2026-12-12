import Foundation
import AgentCore

// MARK: - 长期会话(ADR-0024 4.3):账一直接着;放行记忆与状态块任务态仍按时间清

extension AgentFlow {
    /// 距上次运行结束超过 `window`(或还没有运行过):放行记忆与状态块任务态该清了。不管账。
    static func isStale(lastEndedAt: TimeInterval?, now: TimeInterval, window: TimeInterval) -> Bool {
        guard let lastEndedAt else { return true }
        return now - lastEndedAt > window
    }

    /// 开场那一轮的账:接着这本长期会话往下记(ADR-0024 4.3 第 1 条:没有时间窗、没有条数截断)。
    /// 距上次运行结束超过 `approvalAndTaskStateResetWindow` 只清放行记忆与状态块任务态,账照旧接着;
    /// 清理先于执行器:不能误清本场(Edit 快路径)的放行。
    func openingConversation(_ opening: OpeningInput, recorder: AgentRecorder) async -> Conversation {
        var conversation = lastLog ?? Conversation()
        if let from = lastSessionID {
            await recorder.record(.continuation(.init(from: from, ledgerItems: conversation.items.count)))
        }
        // 重启时补的「已取消」结果(或作废调用的替换)已在账上,随这次运行补记进会话记录
        for entry in unjournaledEntries { await recorder.record(ledger: entry) }
        unjournaledEntries = []
        // 这个文件已经接上了链(写了 continuation 或账条目):下一次运行就接在它之后,不管这一轮怎么收尾——
        // 改写快路径成功时不走循环收尾,若仍接在旧文件之后,链会在这里分叉,重启读到的账与运行期对不上
        if let sessionID = recorder.sessionID, recorder.hasWritten {
            lastSessionID = sessionID
        }
        if Self.isStale(lastEndedAt: lastEndedAt, now: now(), window: approvalAndTaskStateResetWindow) {
            approvalMemory.reset()
            await context.beginNewConversation()  // 状态块:任务态(轨迹/已发现元素/前台)丢弃,已知应用保留(机器事实)
            Self.dbg("距上次运行超过 \(Int(approvalAndTaskStateResetWindow / 60)) 分钟:清放行记忆与状态块任务态,账照旧接着")
        }
        conversation.append(.user(opening.said))
        feed?.startTurn(opening.text, source: opening.source)
        return conversation
    }

    // MARK: - 一场的结局

    /// 一场里几轮结局的轻重(session-end 记最重的那一轮;同样重取后来的)。
    static func severity(_ outcome: JournalEntry.SessionEnd.Outcome) -> Int {
        switch outcome {
        case .empty: 0
        case .rewritten: 1
        case .done: 2
        case .stepLimit: 3
        case .denied: 4
        case .failed: 5
        case .interrupted: 6
        }
    }
}
