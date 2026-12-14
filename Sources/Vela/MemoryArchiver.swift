import AgentCore
import Foundation
import Memory
import Session
import TaskBoard

/// 程序写的两类记忆(ADR-0024 4.9 第 1、2 条):任务档案照看板上的卡写,检查点存档照主 Agent 交来的入账记录写。
/// 不经模型。写失败(`MemoryStore` 自己已重试一次)记警告、不挡运行——兜底是清理前的对账(4.9 第 9 条)。
/// 读写都是同步的文件操作,不放主线程:看板跟随在后台任务里跑,检查点也交给后台任务写。
final class MemoryArchiver: Sendable {
    let store: MemoryStore
    private let warn: @Sendable (String) -> Void

    init(store: MemoryStore, warn: @escaping @Sendable (String) -> Void = { DebugLog.write($0) }) {
        self.store = store
        self.warn = warn
    }

    /// 跟着看板写任务档案:先订阅、再把已结束的卡扫一遍补缺(启动时看板重放完才调;上次没写进的、补发的「进程重启」失败卡都在里面),
    /// 之后卡一进完成 / 失败 / 已停止就写。两步之间结束的卡会被写两次,第二次按任务号查重不再写。
    /// 返回跟随的任务(一直跑;取消即停)
    func follow(_ board: TaskLedger) -> Task<Void, Never> {
        let changes = board.cardChanges()
        let finished = board.allCards.filter { $0.column.isFinished }
        return Task.detached { [self] in
            for card in finished { archive(card) }
            for await card in changes where card.column.isFinished { archive(card) }
        }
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
