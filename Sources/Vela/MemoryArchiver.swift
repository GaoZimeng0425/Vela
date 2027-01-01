import AgentCore
import EventCore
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
    /// 后台写完一条的通知(见 `written()`)
    private let writes = ChangeBroadcast<Written>()

    /// 串行队列上做完的一条后台写
    enum Written: Sendable, Equatable {
        /// 一张卡的任务档案(写进、已有、写不进都算做完)
        case task(String)
        /// 一份检查点存档(出处:会话记录段、账序号)
        case checkpoint(journalID: String?, ledgerSeq: Int)
    }

    init(store: MemoryStore, warn: @escaping @Sendable (String) -> Void = { DebugLog.write($0) }) {
        self.store = store
        self.warn = warn
    }

    /// 跟着看板写任务档案:先订阅、再把已结束的卡扫一遍补缺(启动时看板重放完才调;上次没写进的、补发的「进程重启」失败卡都在里面),
    /// 之后卡一进完成 / 失败 / 已停止就写:看板 apply 返回前就排进队列(同步观察),
    /// 所以 `waitForPendingWrites` 盖得住调它之前已结束的卡。两步之间结束的卡会被写两次,第二次按任务号查重不再写。
    /// 补缺只补结束在会话记录保留期(`AgentSessions.retentionDays`)以内的卡:事件日志留得比会话记录久,
    /// 更早的卡若没有档案,多半是用户手删的,不补回;结束时刻读不出的照补。之后实时结束的卡不受这条限制。
    /// 补缺的那一批在返回前就排进队列了;返回这次跟随(`cancel()` 即停)
    func follow(_ board: TaskLedger, now: Date = Date()) -> CardObservation {
        let observation = board.observeCards { [self] card in
            if card.column.isFinished { archiveLater(card) }
        }
        let floor = now.addingTimeInterval(-Double(AgentSessions.retentionDays) * 86_400).timeIntervalSince1970
        for card in board.allCards where card.column.isFinished && (card.endedAt ?? floor) >= floor {
            archiveLater(card)
        }
        return observation
    }

    /// 只读通知:串行队列上每做完一条后台写(任务档案、检查点存档)推一次。多个订阅方各自一条流;取消即注销
    func written() -> AsyncStream<Written> {
        writes.subscribe()
    }

    /// 排进串行队列写任务档案
    func archiveLater(_ card: TaskCard) {
        queue.async { [self] in
            archive(card)
            writes.send(.task(card.taskID))
        }
    }

    /// 排进串行队列存检查点(主 Agent 的检查点回调在主线程上,写盘放这里)
    func saveCheckpointLater(_ record: CheckpointRecord) {
        queue.async { [self] in
            saveCheckpoint(record)
            writes.send(.checkpoint(journalID: record.journalID, ledgerSeq: record.ledgerSeq))
        }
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

    /// 清理前对账(ADR-0024 4.9 第 9 条「先补后删」;`AgentSessions.prune` 的 `ensureArchived`)。
    /// 开始时一次性取记忆里写全档案的任务号与检查点出处(之后集合查;写到一半的档案不算有),只要还缺的原料。
    /// 交到这里的都是不活着的会话(活着的、本进程还在写的,清理根本不列进来),所以每份缺档案的干活 Agent 会话只有两种:
    /// - 看板上这张卡已结束:照卡写(与平时同一份);
    /// - 否则照会话写:上次进程的运行(有收尾记录取收尾,没有的写「无(进程中断)」),或看板上已经没有这张卡的运行。
    /// 要删的旧段里的每个检查点,没有存档就补。返回前把记忆刷到盘上(这次没写,也可能有前面串行队列写的、还没刷的);
    /// 有没刷上的,这次补过东西的会话记录一并留下不删(与补不进同理,最坏晚删)。
    /// 返回这次不删的会话记录 id。
    /// 在调用方的线程上同步做完(清理本来就在后台);与串行队列上的写并发也没关系——`MemoryStore` 自己加锁、按任务号与出处查重
    func ensureArchived(_ collect: ArchiveCollector, board: TaskLedger) -> Set<String> {
        // 按轮认:卡已经到了更后的轮、那一轮还没写的,也算缺
        let written = store.completeTaskRounds()
        let archived = Set(written.filter { $0.value >= board.card(taskID: $0.key)?.round ?? 1 }.keys)
        let saved = store.checkpointOrigins()
        let sources = collect { !archived.contains($0) }
        var unarchived = Set<String>()
        var wroteFor = Set<String>()
        for run in sources.taskRuns where !archived.contains(run.taskID) {
            let written: Bool
            let card = board.card(taskID: run.taskID)
            if let card, card.column.isFinished {
                written = archive(card)
            } else {
                written = write(Self.taskArchive(run))
            }
            if written { wroteFor.insert(run.journalID) } else { unarchived.insert(run.journalID) }
        }
        for checkpoint in sources.checkpoints
            where !saved.contains(.init(journalID: checkpoint.journalID, ledgerSeq: checkpoint.ledgerSeq)) {
            if checkpoint.journalID == nil {
                warn("检查点 #\(checkpoint.ledgerSeq) 的出处没有会话记录段:补不进时没法留着它所在的记录")
            }
            guard let journalID = checkpoint.journalID else {
                _ = saveCheckpoint(checkpoint)
                continue
            }
            if saveCheckpoint(checkpoint) { wroteFor.insert(journalID) } else { unarchived.insert(journalID) }
        }
        let unflushed = store.flushToDisk()
        if !unflushed.isEmpty {
            warn("记忆有 \(unflushed.count) 个文件或目录打不开、没刷到盘上(下次对账再刷,这次补过的会话记录留着不删):"
                + unflushed.joined(separator: "、"))
            unarchived.formUnion(wroteFor)
        }
        return unarchived
    }

    private func write(_ archive: TaskArchive) -> Bool {
        do {
            try store.archiveTask(archive)
            return true
        } catch {
            warn("任务 \(archive.taskID) 的档案没从会话记录补进记忆(这次不删这份记录):\(error)")
            return false
        }
    }

    /// 一场干活 Agent 的任务会话 → 任务档案(清理前对账补写用):结局与结论取收尾记录,没有收尾记录是「进程中断」;
    /// 派出时刻会话里没有,开工取会话头的创建时刻、结束取收尾记录。用量取收尾记录里记的(ADR-0026 第 3 节),口径与任务卡一致
    static func taskArchive(_ run: ArchiveSources.TaskRun) -> TaskArchive {
        let outcome: TaskArchive.Outcome
        var failure: String?
        switch run.end {
        case nil:
            outcome = .interrupted
        case let end? where end.result == "completed":
            outcome = .completed
        case let end?:
            let reason = TaskFailureReason(rawValue: end.failureReason ?? "error")
            outcome = reason == .stopped ? .stopped : .failed
            failure = TaskFeedBridge.failure(reason, detail: end.detail)
        }
        return TaskArchive(
            taskID: run.taskID, kind: run.kind, instruction: run.instruction ?? TaskCard.unreadableInstruction, outcome: outcome,
            conclusion: run.end?.conclusion, failure: failure, startedAt: run.startedAt, endedAt: run.endedAt,
            steps: run.steps.map { TaskArchive.Step(tool: $0.tool, note: $0.note) }, journalID: run.journalID,
            noticesRead: run.end?.noticesRead, noticesUnread: run.end.map { $0.unreadNotices.count },
            usage: run.end?.usage.map { TaskUsageLine.text(TaskTokenUsage($0)) })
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
            steps: card.roundSteps.map { TaskArchive.Step(tool: $0.tool, note: $0.note) }, journalID: card.journalID,
            noticesRead: card.noticesRead, noticesUnread: card.noticesUnread,
            usage: card.usage.map(TaskUsageLine.text), round: card.round)
    }
}

/// 请求尾部现画的记忆:长期记忆整份(ADR-0068 第 2 条),后面是记忆目录(ADR-0024 4.9 第 10 条)——每条一行,编号、日期、
/// 一行说明,不带正文。每步现读一遍,新写的档案、改过的长期记忆下一步就在里面
struct MemoryCatalogContext: RuntimeContextProviding {
    let store: MemoryStore
    var longTerm: LongTermMemory?

    func render() async -> String {
        [longTerm?.render() ?? "", store.catalog().render()].filter { !$0.isEmpty }.joined(separator: "\n")
    }
}

/// 干活 Agent 只读地带上 `USER.md`(ADR-0068 第 5 条)
struct UserProfileContext: RuntimeContextProviding {
    let longTerm: LongTermMemory

    func render() async -> String { longTerm.render([.user]) }
}
