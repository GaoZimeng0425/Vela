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
    private var watching: Task<Void, Never>?

    init(feed: ChatFeed, usage: TaskUsageFeed = .shared) {
        self.feed = feed
        self.usage = usage
    }

    /// 开始跟看板走:先订阅、再把现有的卡全搬一遍(两步之间的变化会在流里再推一次,以新为准,不会漏)。
    func start(board: TaskLedger) {
        watching?.cancel()
        let changes = board.cardChanges()
        for card in board.allCards {
            usage.track(card)
            feed.updateTask(Self.entry(card))
        }
        watching = Task { @MainActor [weak self] in
            for await card in changes {
                guard let self else { break }
                self.usage.track(card)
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

/// 会话记录里记的中立用量 → 看板的形状(每步用量显示用):字段同形,可选项原样带过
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

/// 读某一步那条回复的用量(ADR-0026 第 3 节):每步的用量在会话记录的条目行(`ItemRecord.usage`)上,
/// 挂在带这个调用 id 的那条模型回复上。找法与 `SessionJournal.taskRunStepResult` 同款:
/// 按调用 id 搜行,只认原样追加的条目(压缩改写过的不算);读不出(旧任务、接口没回报)为 nil
struct TaskStepUsageReader: Sendable {
    /// 会话记录目录
    let directory: URL
    /// 应用自己的会话记录目录(`ChatTaskActions.stepUsage` 的默认值用)
    static let standard = TaskStepUsageReader(directory: VelaHome.url("sessions"))

    func read(_ journalID: String, callID: String) -> TaskTokenUsage? {
        guard SessionJournal.isWellFormedID(journalID) else { return nil }
        let url = SessionJournal(directory: directory).fileURL(for: journalID)
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        // 查找串与写记录用同一种编码(不转义斜杠),id 里带 / 也对得上
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        guard let needle = try? String(decoding: encoder.encode(callID), as: UTF8.self) else { return nil }
        let decoder = JSONDecoder()
        for raw in text.split(separator: "\n") where raw.contains(needle) {
            guard let line = try? decoder.decode(JournalLine.self, from: Data(raw.utf8)),
                  case .item(let record) = line.entry, record.mark == nil,
                  case .assistant(let message) = record.item,
                  message.calls.contains(where: { $0.id == callID }) else { continue }
            return record.usage.map(TaskTokenUsage.init)
        }
        return nil
    }
}
