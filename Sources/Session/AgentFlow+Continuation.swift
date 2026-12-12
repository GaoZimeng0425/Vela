import Foundation
import AgentCore

// MARK: - 会话延续(ADR-0014):只给一次运行的开场那一轮用;运行内部各轮接着 serve 手里的账

extension AgentFlow {
    /// 延续种子构造(纯函数):时间窗内有上次日志 → 预算截断后追加新指令;否则全新开。
    /// 「是追问还是全新任务」不在此判定——带上去由模型结合新指令自行分辨(与原版 VoiceOS 同语义)。
    static func makeConversation(
        transcript: String,
        pointed: [PointingInput] = [],
        lastLog: Conversation?,
        lastEndedAt: TimeInterval?,
        now: TimeInterval,
        window: TimeInterval,
        budget: Int
    ) -> (conversation: Conversation, continuing: Bool) {
        makeConversation(said: [PointingMessage.render(transcript: transcript, pointed: pointed)], lastLog: lastLog,
                         lastEndedAt: lastEndedAt, now: now, window: window, budget: budget)
    }

    /// 同上,入参是已渲染好的 user 条目(排队格一条开一轮时可能是一批插话)。
    static func makeConversation(
        said: [String], lastLog: Conversation?, lastEndedAt: TimeInterval?, now: TimeInterval, window: TimeInterval, budget: Int
    ) -> (conversation: Conversation, continuing: Bool) {
        let added = said.map { ConversationItem.user($0) }
        guard let lastLog, !lastLog.items.isEmpty,
              let endedAt = lastEndedAt, now - endedAt <= window else {
            return (Conversation(items: added), false)
        }
        return (added.reduce(lastLog.truncatedForContinuation(maxItems: budget)) { $0.appending($1) }, true)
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
