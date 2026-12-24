import AgentCore
import EventCore
import Session
import TaskBoard

/// 干活 Agent 交回的事件怎么写(纯函数,不碰任务池的状态)
extension WorkerAgentPool {
    /// 一轮不是自己走完的是怎么断的
    enum Halt: Sendable, Equatable {
        case stopped, restart
    }

    /// 结束了的任务接着做要用的几样
    struct Ended: Sendable, Equatable {
        let kind: String
        /// 原来那场会话;没开工过为 nil
        let sessionID: String?
        let round: Int
        let instruction: String
        /// 是被停掉或重启时断掉的:别的任务的捎话不叫它(ADR-0043)
        var halt: Halt?
    }

    /// 事件编号的前缀:第一轮就是任务号(与旧日志逐字相同),第二轮起带轮次——编号重了会被 hub 当重复丢掉
    static func eventIDPrefix(_ taskID: String, round: Int) -> String {
        round > 1 ? "\(taskID):r\(round)" : taskID
    }

    /// 用量合计写进结果事件的正文(ADR-0026 第 3 节):看板按 `TaskTokenUsage` 读,键名一样;没回报的可选项不写
    static func usageJSON(_ usage: AgentCore.TokenUsage) -> JSON {
        var object: [String: JSON] = [
            "input": .number(Double(usage.input)),
            "output": .number(Double(usage.output)),
            "total": .number(Double(usage.total)),
        ]
        if let cached = usage.cachedInput { object["cachedInput"] = .number(Double(cached)) }
        if let reasoning = usage.reasoningOutput { object["reasoningOutput"] = .number(Double(reasoning)) }
        return .object(object)
    }

    /// 结果带上 MCP 的事实(2026-12-21,ADR-0018):完成的接在结论后面、失败的接在说明后面,没有说明就以事实为说明,
    /// 最多带 3 条;已停止的不带——用户自己停的,结果只说停止。没有事实的原样交回
    static func withMCPFacts(_ result: WorkerTaskResult, facts: [String]) -> WorkerTaskResult {
        guard !facts.isEmpty else { return result }
        let facts = facts.prefix(3).joined(separator: "\n")
        switch result.outcome {
        case .completed(let conclusion):
            return WorkerTaskResult(outcome: .completed(conclusion: conclusion + "\n" + facts), journalID: result.journalID,
                                    noticesRead: result.noticesRead, noticesUnread: result.noticesUnread, usage: result.usage,
                                    unread: result.unread)
        case .failed(.stopped, _):
            return result
        case .failed(let failure, let detail):
            let joined = [detail, facts].compactMap { $0 }.joined(separator: "\n")
            return WorkerTaskResult(outcome: .failed(failure, detail: joined.isEmpty ? nil : joined), journalID: result.journalID,
                                    noticesRead: result.noticesRead, noticesUnread: result.noticesUnread, usage: result.usage)
        }
    }

    /// 任务结果那一条事件(完成或失败):正文带捎话的情况、会话记录 id、用量合计;失败带原因、说明与停止的来源
    static func resultEvent(_ taskID: String, result: WorkerTaskResult, stoppedByUser: Bool = false, round: Int = 1) -> SourceEvent {
        var body: [String: JSON] = [
            "noticesRead": .number(Double(result.noticesRead)),
            "noticesUnread": .number(Double(result.noticesUnread)),
        ]
        if round > 1 { body["round"] = .number(Double(round)) }
        let prefix = eventIDPrefix(taskID, round: round)
        if let journalID = result.journalID { body["journalID"] = .string(journalID) }
        if let usage = result.usage { body["usage"] = Self.usageJSON(usage) }
        let event: SourceEvent
        switch result.outcome {
        case .completed(let conclusion):
            body["conclusion"] = .string(conclusion)
            event = SourceEvent(id: "\(prefix):completed", type: "task.completed", subject: taskID,
                                summary: String(conclusion.prefix(80)), body: .object(body))
        case .failed(let failure, let detail):
            body["reason"] = .string(failure.rawValue)
            if let detail { body["detail"] = .string(detail) }
            if stoppedByUser { body["stoppedBy"] = .string(Self.stoppedByUserValue) }
            event = SourceEvent(id: "\(prefix):failed", type: "task.failed", subject: taskID,
                                summary: detail.map { String($0.prefix(80)) } ?? failure.rawValue, body: .object(body))
        }
        return event
    }
}

extension WorkerAgentPool.Ended {
    /// 看板上一张已结束的卡;没结束、读不出种类的为 nil
    init?(_ card: TaskCard) {
        guard card.column.isFinished, let kind = card.kind else { return nil }
        let halt: WorkerAgentPool.Halt? = card.column == .stopped ? .stopped
            : card.failureReason == .processRestart ? .restart : nil
        self.init(kind: kind, sessionID: card.journalID, round: card.round, instruction: card.instruction, halt: halt)
    }
}
