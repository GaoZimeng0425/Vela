import AgentCore
import Foundation
import Session
import TaskBoard

/// 把任务看板的状态变化转交给消息列表(ADR-0024 4.6 第 7 条、4.7 第 1 条):消息列表不连 EventHub、Session 不认识看板,
/// 由组装根在两边之间搬一道——看板的卡换成消息列表自己的形状(`ChatFeed.TaskEntry`)。
@MainActor
final class TaskFeedBridge {
    private let feed: ChatFeed
    /// 用量另记一份(卡的那一行读它;`TaskEntry` 没有这个字段)
    private let usage: TaskUsageFeed
    /// 旧任务的步骤补内容;不给就不补
    private let backfill: TaskStepBackfill?
    private var watching: Task<Void, Never>?

    init(feed: ChatFeed, usage: TaskUsageFeed = .shared, backfill: TaskStepBackfill? = nil) {
        self.feed = feed
        self.usage = usage
        self.backfill = backfill
    }

    /// 开始跟看板走:先订阅、再把现有的卡全搬一遍(两步之间的变化会在流里再推一次,以新为准,不会漏)。
    func start(board: TaskLedger) {
        watching?.cancel()
        let changes = board.cardChanges()
        for card in board.allCards { show(card) }
        watching = Task { @MainActor [weak self] in
            for await card in changes {
                guard let self else { break }
                self.show(card)
            }
        }
        backfill?.onFilled = { [weak self, weak board] journalID in
            for card in board?.allCards ?? [] where card.journalID == journalID { self?.show(card) }
        }
    }

    private func show(_ card: TaskCard) {
        usage.track(card)
        feed.updateTask(Self.entry(card, fills: backfill?.fills(for: card) ?? [:]))
    }

    isolated deinit {
        watching?.cancel()
    }

    func stop() {
        watching?.cancel()
        watching = nil
    }

    /// 看板上的一张卡 → 消息列表里的任务卡。`fills`:旧步骤从会话记录里补的(`TaskStepBackfill`)
    static func entry(_ card: TaskCard, fills: TaskStepBackfill.Fills = [:]) -> ChatFeed.TaskEntry {
        ChatFeed.TaskEntry(
            taskID: card.taskID, kind: card.kind, instruction: card.instruction, stage: stage(card.column),
            worker: card.worker, steps: card.steps.map { step($0, fills: fills) },
            conclusion: card.conclusion, failure: failure(card), journalID: card.journalID,
            dispatchedAt: card.dispatchedAt, endedAt: card.endedAt, round: card.round,
            roundStepStart: card.steps.count - card.roundSteps.count, dispatchedBy: card.dispatchedBy,
            todoNumber: card.todoNumber)
    }

    /// 等待记录:说完了、在等派出去的回来时记的那一步
    nonisolated static func isWait(_ step: TaskStep) -> Bool {
        step.tool == TaskDispatchReceipt.toolName && step.callID?.hasPrefix(ToolActivity.waitCallPrefix) == true
    }

    /// 与 `ChatFeed.TaskEntry.isWaiting` 同一个判定,不用为它整张卡折一遍
    nonisolated static func isWaiting(_ card: TaskCard) -> Bool {
        guard card.column == .running, let step = card.roundSteps.last(where: { $0.state == .running }) ?? card.roundSteps.last
        else { return false }
        return isWait(step)
    }

    /// 卡上的一步。手机那边也从这里折,两端的动作名与说明是同一份。
    /// 没有说明的旧步骤:说明用补来的;走完了的,结果也按现在的规矩重认(分得出「未执行」与「无结果」)
    nonisolated static func step(_ step: TaskStep, fills: TaskStepBackfill.Fills = [:]) -> ChatFeed.TaskEntry.Step {
        let state: ChatFeed.TaskEntry.Step.State = switch step.state {
        case .running: .running
        case .ok: .ok
        case .failed: .failed
        }
        // 等待记录:写「在等 N 件」,没有可点开的内容
        if isWait(step) {
            let count = step.note.hasPrefix(ToolActivity.action(of: ToolActivity.waitStep))
                ? step.note.dropFirst(2).trimmingCharacters(in: .whitespaces) : step.note
            return .init(tool: ToolActivity.waitStep, note: step.note, callID: nil, detail: count, state: state)
        }
        guard TaskStepBackfill.lacksDetail(step), let fill = step.callID.flatMap({ fills[$0] }) else {
            return .init(tool: step.tool, note: step.note, callID: step.callID, detail: step.detail, state: state)
        }
        guard state != .running, let ok = fill.ok else {
            return .init(tool: step.tool, note: step.note, callID: step.callID, detail: fill.detail, state: state)
        }
        return .init(tool: step.tool, note: fill.note, callID: step.callID, detail: fill.detail, state: ok ? .ok : .failed)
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

// MARK: - 任务卡上的用量一行(ADR-0026 第 3 节)

/// 「token 输入 28K(缓存 72%)· 输出 3K」的写法:任务卡那一行与任务档案末尾那一行(批次二·乙)同一口径。
/// 数目用 `TokenCount.short`(实施评审 2026-12-17 定,全应用只有这一种写法);缓存占比 = cachedInput / input,
/// 取整到百分数,没回报缓存(或输入为 0,除不出来)不写括号
enum TaskUsageLine {
    static func text(_ usage: TaskTokenUsage) -> String {
        let cached = usage.cachedInput.flatMap { cached -> String? in
            guard usage.input > 0 else { return nil }
            return "(缓存 \(Int((Double(cached) / Double(usage.input) * 100).rounded()))%)"
        }
        return "token 输入 \(TokenCount.short(usage.input))\(cached ?? "")· 输出 \(TokenCount.short(usage.output))"
    }
}

/// 会话日志里记的用量 → 看板的形状(每步用量显示用):字段同形,可选项原样带过
extension TaskTokenUsage {
    init(_ usage: TokenUsage) {
        self.init(input: usage.input, output: usage.output, cachedInput: usage.cachedInput,
                  reasoningOutput: usage.reasoningOutput, total: usage.total)
    }
}

/// 任务卡用量一行的数据源。消息列表里的卡读 `ChatFeed.TaskEntry`(Session 的形状,没有用量字段——
/// 会话层那一路在改),所以桥在转交看板的卡时把用量另记一份在这里,窗口与任务面板三种样式里的卡都读它。
/// 任务号 → 用量:用量随结果事件到卡上,重启由看板重放补齐
@MainActor
final class TaskUsageFeed: ObservableObject {
    @Published private(set) var usageByTask: [String: TaskTokenUsage] = [:]
    /// 窗口与面板的卡默认都读这一份(接线在桥上,视图不另传)
    static let shared = TaskUsageFeed()

    func track(_ card: TaskCard) {
        guard let usage = card.usage else { return }
        usageByTask[card.taskID] = usage
    }
}
