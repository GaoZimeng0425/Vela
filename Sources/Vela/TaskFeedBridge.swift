import Foundation
import Session
import TaskBoard

/// 把任务看板的状态变化转交给消息列表(ADR-0024 4.6 第 7 条、4.7 第 1 条):消息列表不连 EventHub、Session 不认识看板,
/// 由组装根在两边之间搬一道——看板的卡换成消息列表自己的形状(`ChatFeed.TaskEntry`)。
@MainActor
final class TaskFeedBridge {
    private let feed: ChatFeed
    private var watching: Task<Void, Never>?

    init(feed: ChatFeed) {
        self.feed = feed
    }

    /// 开始跟看板走:先订阅、再把现有的卡全搬一遍(两步之间的变化会在流里再推一次,以新为准,不会漏)。
    func start(board: TaskLedger) {
        watching?.cancel()
        let changes = board.cardChanges()
        for card in board.allCards { feed.updateTask(Self.entry(card)) }
        watching = Task { @MainActor [weak self] in
            for await card in changes {
                guard let self else { break }
                self.feed.updateTask(Self.entry(card))
            }
        }
    }

    isolated deinit {
        watching?.cancel()
    }

    func stop() {
        watching?.cancel()
        watching = nil
    }

    /// 看板上的一张卡 → 消息列表里的任务卡
    static func entry(_ card: TaskCard) -> ChatFeed.TaskEntry {
        ChatFeed.TaskEntry(
            taskID: card.taskID, kind: card.kind, instruction: card.instruction, stage: stage(card.column),
            worker: card.worker, steps: card.steps.map { .init(tool: $0.tool, note: $0.note, callID: $0.callID) },
            conclusion: card.conclusion, failure: failure(card), journalID: card.journalID,
            dispatchedAt: card.dispatchedAt, endedAt: card.endedAt)
    }

    static func stage(_ column: TaskColumn) -> ChatFeed.TaskEntry.Stage {
        switch column {
        case .dispatched: .dispatched
        case .running: .running
        case .awaitingApproval: .awaitingApproval
        case .completed: .completed
        case .failed: .failed
        case .stopped: .stopped
        }
    }

    /// 失败或停止的一句话:原因 + 补充说明(任务档案也用这一句,后台写记忆时调)
    nonisolated static func failure(_ card: TaskCard) -> String? {
        card.failureReason.map { failure($0, detail: card.failureDetail) }
    }

    /// 原因 + 补充说明的人话(清理前对账从会话记录的收尾行补档案也用这一句)
    nonisolated static func failure(_ reason: TaskFailureReason, detail: String?) -> String {
        let title = switch reason {
        case .stepsExhausted: "步数用尽"
        case .stuck: "原地打转"
        case .approvalDenied: "放行被拒"
        case .error: "出错"
        case .stopped: "已停止"
        case .processRestart: "进程重启,没做完"
        case .truncated: "输出被截断"
        case .other(let raw): raw
        }
        return detail.map { "\(title):\($0)" } ?? title
    }
}
