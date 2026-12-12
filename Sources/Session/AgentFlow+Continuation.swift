import Foundation
import AgentCore

// MARK: - 长期会话(ADR-0024 4.3):账一直接着;放行记忆与状态块任务态仍按时间清

extension AgentFlow {
    /// 距上次运行结束超过 `window`(或还没有运行过):放行记忆与状态块任务态该清了。不管账。
    static func isStale(lastEndedAt: TimeInterval?, now: TimeInterval, window: TimeInterval) -> Bool {
        guard let lastEndedAt else { return true }
        return now - lastEndedAt > window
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
