import AgentCore
import Foundation
import Memory
import Session
import TaskBoard

/// 程序写的两类记忆(ADR-0024 4.9 第 1、2 条):任务档案照看板上的卡写,检查点存档照主 Agent 交来的入账记录写。
/// 不经模型。写失败(`MemoryStore` 自己已重试一次)记警告、不挡运行——兜底是清理前的对账(4.9 第 9 条)。
/// 读写都是同步的文件操作,不放主线程:后台写一律排进自己的一条串行队列(任务档案、检查点存档同一条),
/// 应用退出时等它写完(有上限,`waitForPendingWrites`)。
final class MemoryArchiver: Sendable {
    let store: MemoryStore
    private let warn: @Sendable (String) -> Void
    /// 后台写的串行队列:一次写一条,先来先写
    let queue = DispatchQueue(label: "vela.memory.archiver")

    init(store: MemoryStore, warn: @escaping @Sendable (String) -> Void = { DebugLog.write($0) }) {
        self.store = store
        self.warn = warn
    }

    /// 跟着看板写任务档案:先订阅、再把已结束的卡扫一遍补缺(启动时看板重放完才调;上次没写进的、补发的「进程重启」失败卡都在里面),
    /// 之后卡一进完成 / 失败 / 已停止就写。两步之间结束的卡会被写两次,第二次按任务号查重不再写。
    /// 补缺只补结束在会话记录保留期(`SessionJournal.retentionDays`)以内的卡:事件日志留得比会话记录久,
    /// 更早的卡若没有档案,多半是用户手删的,不补回;结束时刻读不出的照补。之后实时结束的卡不受这条限制。
    /// 补缺的那一批在返回前就排进队列了;返回跟随的任务(一直跑;取消即停)
    func follow(_ board: TaskLedger, now: Date = Date()) -> Task<Void, Never> {
        let changes = board.cardChanges()
        let floor = now.addingTimeInterval(-Double(SessionJournal.retentionDays) * 86_400).timeIntervalSince1970
        for card in board.allCards where card.column.isFinished && (card.endedAt ?? floor) >= floor {
            archiveLater(card)
        }
        return Task.detached { [self] in
            for await card in changes where card.column.isFinished { archiveLater(card) }
        }
    }

    /// 排进串行队列写任务档案
    func archiveLater(_ card: TaskCard) {
        queue.async { [self] in archive(card) }
    }

    /// 排进串行队列存检查点(主 Agent 的检查点回调在主线程上,写盘放这里)
    func saveCheckpointLater(_ record: CheckpointRecord) {
        queue.async { [self] in saveCheckpoint(record) }
    }

    /// 等已排进队列的写都做完,最多等 `timeout`(应用退出时调,不让退出卡住)。做完了返回 true
    @discardableResult
    func waitForPendingWrites(timeout: Duration) -> Bool {
        let drained = DispatchSemaphore(value: 0)
        queue.async { drained.signal() }
        let parts = timeout.components
        let seconds = Double(parts.seconds) + Double(parts.attoseconds) / 1e18
        return drained.wait(timeout: .now() + seconds) == .success
    }

    /// 写一张已结束的卡的档案(同一任务号已有就不写);没结束的卡不写。写不进返回 false 并记警告
    @discardableResult
    func archive(_ card: TaskCard) -> Bool {
        guard let archive = Self.taskArchive(card) else { return false }
        do {
            try store.archiveTask(archive)
            return true
        } catch {
            warn("任务 \(card.taskID) 的档案没写进记忆(清理前对账会补):\(error)")
            return false
        }
    }

    /// 存一份检查点(同一出处已有就不写)。写不进返回 false 并记警告
    @discardableResult
    func saveCheckpoint(_ record: CheckpointRecord) -> Bool {
        do {
            try store.saveCheckpoint(CheckpointArchive(text: record.text, journalID: record.journalID,
                                                       ledgerSeq: record.ledgerSeq, recordedAt: record.recordedAt))
            return true
        } catch {
            warn("检查点 #\(record.ledgerSeq) 没存进记忆(清理前对账会补):\(error)")
            return false
        }
    }

    /// 看板上一张已结束的卡 → 任务档案(字段逐项取自卡;步骤 = 卡上的工具名 + 一句话)。没结束的为 nil
    static func taskArchive(_ card: TaskCard) -> TaskArchive? {
        let outcome: TaskArchive.Outcome
        switch card.column {
        case .completed: outcome = .completed
        case .failed: outcome = .failed
        case .stopped: outcome = .stopped
        case .dispatched, .running, .awaitingApproval: return nil
        }
        return TaskArchive(
            taskID: card.taskID, kind: card.kind, instruction: card.instruction, outcome: outcome, conclusion: card.conclusion,
            failure: TaskFeedBridge.failure(card), dispatchedAt: card.dispatchedAt.map(Date.init(timeIntervalSince1970:)),
            startedAt: card.startedAt.map(Date.init(timeIntervalSince1970:)),
            endedAt: card.endedAt.map(Date.init(timeIntervalSince1970:)),
            steps: card.steps.map { TaskArchive.Step(tool: $0.tool, note: $0.note) }, journalID: card.journalID,
            noticesRead: card.noticesRead, noticesUnread: card.noticesUnread)
    }
}

/// 请求尾部现画的记忆目录(ADR-0024 4.9 第 10 条):每条一行——编号、日期、一行说明,不带正文。每步现读一遍记忆
/// (按文件修改时间缓存解析),新写的档案、笔记下一步就在目录里
struct MemoryCatalogContext: RuntimeContextProviding {
    let store: MemoryStore

    func render() async -> String {
        store.catalog().render()
    }
}
