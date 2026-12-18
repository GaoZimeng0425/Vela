import AgentCore
import Foundation
import Testing
@testable import Memory
@testable import Session
@testable import TaskBoard
@testable import Vela

/// 清理前对账的组装根一侧(ADR-0024 4.9 第 9 条;第 6 节第 7 步验收):手动删掉的档案、检查点存档先补回,旧记录才删;
/// 补不进、任务还在跑的,这次不删。
@Suite("记忆·清理前对账", .timeLimit(.minutes(1)))
struct MemoryReconcileTests {
    /// 记录都是本进程开的
    static let ownRuns: @Sendable (String) -> Bool = { _ in true }
    /// 记录都是上次进程开的
    static let earlierRuns: @Sendable (String) -> Bool = { _ in false }

    private func makeStore() -> MemoryStore {
        MemoryStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent("vela-reconcile-\(UUID().uuidString)"))
    }

    private func makeJournal() -> SessionJournal {
        SessionJournal(directory: FileManager.default.temporaryDirectory.appendingPathComponent("vela-reconcile-j-\(UUID().uuidString)"))
    }

    private func age(_ journal: SessionJournal, _ id: String, days: Double = 40) throws {
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-days * 86_400)],
                                              ofItemAtPath: journal.fileURL(for: id).path)
    }

    private func exists(_ journal: SessionJournal, _ id: String) -> Bool {
        FileManager.default.fileExists(atPath: journal.fileURL(for: id).path)
    }

    /// 写一份 40 天前的干活 Agent 会话记录;`end` 为 nil = 没有收尾行(进程中途退出)
    private func writeTaskRun(_ journal: SessionJournal, id: String, taskID: String, instruction: String = "扫下载文件夹",
                              end: JournalEntry.TaskRunEnd?) async throws {
        let tape = SessionTape(id: id, journal: journal, now: Date.init)
        await tape.record(.sessionStart(.init(kind: .task, taskRun: .init(taskID: taskID, profile: "desktop", triggerSeq: 3, rootSeq: 1))))
        await tape.record(.item(ItemRecord(item: .user("〔任务 \(taskID) · desktop〕\n\(instruction)"), ledgerSeq: 1)))
        await tape.record(.item(ItemRecord(item: .toolResult(callID: "c1", name: "run_script", result: .success("列出了 7 个文件")),
                                           ms: 50, ledgerSeq: 2)))
        if let end { await tape.record(.sessionEnd(.init(outcome: .done, totalMs: 100, taskRun: end))) }
        try age(journal, id)
    }

    private func finishedCard(_ board: TaskLedger, _ taskID: String) throws {
        try board.apply(TaskBoardEvent(seq: 1, type: "task.desktop", subject: taskID, source: "main", recordedAt: Date().timeIntervalSince1970 - 60,
                                       body: Data(#"{"instruction":"扫下载文件夹"}"#.utf8)))
        try board.apply(TaskBoardEvent(seq: 2, type: "task.completed", subject: taskID, source: "desktop",
                                       recordedAt: Date().timeIntervalSince1970, body: Data(#"{"conclusion":"7 个"}"#.utf8)))
    }

    @Test("手动删掉一条档案再触发清理:档案先补回(照看板上的卡),旧记录才删")
    func deletedArchiveRestoredBeforePrune() async throws {
        let store = makeStore()
        let archiver = MemoryArchiver(store: store)
        let board = TaskLedger()
        try finishedCard(board, "t-1")
        #expect(archiver.archive(try #require(board.card(taskID: "t-1"))))
        // 用户手删了档案文件
        try FileManager.default.removeItem(at: store.directory.appendingPathComponent("tasks"))
        #expect(store.taskArchive(taskID: "t-1") == nil)
        let journal = makeJournal()
        let id = "20200101-100000-000001"
        try await writeTaskRun(journal, id: id, taskID: "t-1", end: .init(result: "completed", conclusion: "7 个"))
        let order = OrderProbe()
        journal.prune(keepingDays: 30, ensureArchived: { collect in
            let unarchived = archiver.ensureArchived(collect, board: board, openedHere: Self.ownRuns)
            // 对完账、还没删:档案已补回,记录还在
            order.note(archived: store.taskArchive(taskID: "t-1") != nil,
                       stillOnDisk: FileManager.default.fileExists(atPath: journal.fileURL(for: id).path))
            return unarchived
        })
        #expect(order.seen == [.init(archived: true, stillOnDisk: true)])
        // 补回的是照卡写的那份(卡上有派出时刻,会话记录里没有)
        #expect(store.taskArchive(taskID: "t-1")?.conclusion == "7 个")
        #expect(store.taskArchive(taskID: "t-1")?.dispatchedAt != nil)
        #expect(!exists(journal, id))
    }

    final class OrderProbe: @unchecked Sendable {
        struct Seen: Equatable { let archived: Bool; let stillOnDisk: Bool }
        private let lock = NSLock()
        private var list: [Seen] = []
        func note(archived: Bool, stillOnDisk: Bool) { lock.withLock { list.append(Seen(archived: archived, stillOnDisk: stillOnDisk)) } }
        var seen: [Seen] { lock.withLock { list } }
    }

    @Test("看板上没有这张卡:照会话记录补——收尾行给结局与结论;没有收尾行的写「无(进程中断)」;密钥照样抹掉")
    func restoredFromJournal() async throws {
        let store = makeStore()
        let journal = makeJournal()
        try await writeTaskRun(journal, id: "20200101-100000-000001", taskID: "t-done",
                               instruction: "用 sk-proj-abcdefghijklmnopqrstuvwxyz0123456789 调接口",
                               end: .init(result: "completed", conclusion: "调通了", noticesRead: 1, unreadNotices: ["x"]))
        try await writeTaskRun(journal, id: "20200101-100000-000002", taskID: "t-crash", end: nil)
        try await writeTaskRun(journal, id: "20200101-100000-000003", taskID: "t-stop",
                               end: .init(result: "failed", failureReason: "stopped"))
        let archiver = MemoryArchiver(store: store)
        journal.prune(keepingDays: 30, ensureArchived: { archiver.ensureArchived($0, board: TaskLedger(), openedHere: Self.earlierRuns) })
        let done = try #require(store.taskArchive(taskID: "t-done"))
        #expect(done.outcome == .completed && done.conclusion == "调通了" && done.kind == "desktop")
        #expect(done.instruction == "用 〔已抹掉的密钥〕 调接口")
        #expect(done.steps == [.init(tool: "run_script", note: "列出了 7 个文件")])
        #expect(done.journalID == "20200101-100000-000001" && done.noticesRead == 1 && done.noticesUnread == 1)
        let crash = try #require(store.taskArchive(taskID: "t-crash"))
        #expect(crash.outcome == .interrupted && crash.endedAt == nil)
        let crashEntry = try #require(store.entry(id: "t-crash"))
        #expect(crashEntry.body.contains("无(进程中断)"))
        #expect(store.taskArchive(taskID: "t-stop")?.outcome == .stopped)
        #expect(store.taskArchive(taskID: "t-stop")?.failure == "已停止")
        for n in 1...3 { #expect(!exists(journal, "20200101-100000-00000\(n)")) }
    }

    @Test("本进程开的运行、卡没结束也没收尾行:当在跑,不补「进程中断」,这份记录这次也不删;补不进记忆的同样不删")
    func inFlightAndFailuresKept() async throws {
        let journal = makeJournal()
        try await writeTaskRun(journal, id: "20200101-100000-000001", taskID: "t-run", end: nil)
        let board = TaskLedger()
        try board.apply(TaskBoardEvent(seq: 1, type: "task.desktop", subject: "t-run", source: "main", recordedAt: 1,
                                       body: Data(#"{"instruction":"还在跑"}"#.utf8)))
        let store = makeStore()
        journal.prune(keepingDays: 30, ensureArchived: { MemoryArchiver(store: store).ensureArchived($0, board: board, openedHere: Self.ownRuns) })
        #expect(store.taskArchive(taskID: "t-run") == nil)
        #expect(exists(journal, "20200101-100000-000001"))

        // 记忆目录的位置被文件占着:补不进,不删
        let blocker = FileManager.default.temporaryDirectory.appendingPathComponent("vela-reconcile-blocked-\(UUID().uuidString)")
        try Data("x".utf8).write(to: blocker)
        let blocked = MemoryArchiver(store: MemoryStore(directory: blocker), warn: { _ in })
        let journal2 = makeJournal()
        try await writeTaskRun(journal2, id: "20200101-100000-000002", taskID: "t-2", end: .init(result: "completed"))
        journal2.prune(keepingDays: 30, ensureArchived: { blocked.ensureArchived($0, board: TaskLedger(), openedHere: Self.earlierRuns) })
        #expect(exists(journal2, "20200101-100000-000002"))
    }

    @Test("手动删掉一份检查点存档再触发清理:要删的旧段里的检查点先补回,段才删")
    func deletedCheckpointRestoredBeforePrune() async throws {
        let journal = makeJournal()
        func user(_ n: Int) -> LedgerEntry { LedgerEntry(seq: n, kind: .item(.user("用户说:「\(n)」"), .append)) }
        func compaction(_ start: Int, _ covered: [Int], floor: Int) -> [LedgerEntry] {
            [LedgerEntry(seq: start, kind: .compactionStart(CompactionStart(reason: .stepBoundary))),
             LedgerEntry(seq: start + 1, kind: .compactionSummary(CompactionSummary(covered: covered, model: "glm", draft: "稿"))),
             LedgerEntry(seq: start + 2, kind: .item(.user("〔检查点〕\n## 6. 当前工作\n第 \(start + 2) 号"),
                                                     .replace(firstSeq: covered[0], lastSeq: covered.last!, anchorSeq: 1, summarySeq: start + 1))),
             LedgerEntry(seq: start + 3, kind: .compactionEnd(CompactionEnd(viewFloorSeq: floor)))]
        }
        let segments = [(1...4).map(user), compaction(5, [1, 2, 3, 4], floor: 6) + [user(9)], compaction(10, [7, 9], floor: 11) + [user(14)]]
        var ids: [String] = []
        for (index, entries) in segments.enumerated() {
            let id = String(format: "202001%02d-100000-cccccc", index + 1)
            let tape = SessionTape(id: id, journal: journal, now: Date.init)
            await tape.record(.sessionStart(.init(kind: .agent)))
            if let previous = ids.last { await tape.record(.continuation(.init(from: previous, ledgerItems: 0))) }
            for entry in entries { await tape.record(.ledger(entry)) }
            try age(journal, id)
            ids.append(id)
        }
        let store = makeStore()
        let archiver = MemoryArchiver(store: store)
        // 当时存过一份,用户手删了
        #expect(archiver.saveCheckpoint(CheckpointRecord(journalID: ids[1], ledgerSeq: 7, text: "旧", recordedAt: Date())))
        try FileManager.default.removeItem(at: store.directory.appendingPathComponent("checkpoints"))
        #expect(!store.hasCheckpoint(journalID: ids[1], ledgerSeq: 7))
        journal.prune(keepingDays: 30, ensureArchived: { archiver.ensureArchived($0, board: TaskLedger(), openedHere: Self.ownRuns) })
        #expect(store.hasCheckpoint(journalID: ids[1], ledgerSeq: 7))
        #expect(store.entries().first { $0.kind == .checkpointArchive }?.line == "第 7 号")
        #expect(ids.map { exists(journal, $0) } == [false, false, true])
    }

    @Test("写到一半的档案(没有「原文」一行)不算已有:对账照卡补全,记录在写全之后才删")
    func halfArchiveCompletedBeforePrune() async throws {
        let store = makeStore()
        let archiver = MemoryArchiver(store: store)
        let board = TaskLedger()
        try finishedCard(board, "t-1")
        #expect(archiver.archive(try #require(board.card(taskID: "t-1"))))
        // 截掉「原文」一行:像写到一半就崩了
        let tasks = store.directory.appendingPathComponent("tasks")
        let month = try #require(try FileManager.default.contentsOfDirectory(atPath: tasks.path).first)
        let url = tasks.appendingPathComponent(month)
        let text = try String(contentsOf: url, encoding: .utf8)
        try text.split(separator: "\n").filter { !$0.hasPrefix("原文") }.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
        #expect(store.taskArchive(taskID: "t-1") != nil && !store.hasCompleteTaskArchive(taskID: "t-1"))
        let journal = makeJournal()
        let id = "20200101-100000-000001"
        try await writeTaskRun(journal, id: id, taskID: "t-1", end: .init(result: "completed", conclusion: "7 个"))
        let order = OrderProbe()
        journal.prune(keepingDays: 30, ensureArchived: { collect in
            let unarchived = archiver.ensureArchived(collect, board: board, openedHere: Self.ownRuns)
            order.note(archived: store.hasCompleteTaskArchive(taskID: "t-1"),
                       stillOnDisk: FileManager.default.fileExists(atPath: journal.fileURL(for: id).path))
            return unarchived
        })
        #expect(order.seen == [.init(archived: true, stillOnDisk: true)])
        // 读回取写全的那节(补写的,带「原文」一行)
        #expect(store.entry(id: "t-1")?.body.contains("\n原文") == true)
        #expect(!exists(journal, id))
    }

    @Test("一处判定:看板没卡、本进程开的、没收尾行 → 当在跑不补不删;同样的记录是上次进程开的 → 补「进程中断」")
    func launchTimeDecidesInterrupted() async throws {
        let journal = makeJournal()
        let id = "20200101-100000-000001"
        try await writeTaskRun(journal, id: id, taskID: "t-new", end: nil)
        let store = makeStore()
        let archiver = MemoryArchiver(store: store)
        journal.prune(keepingDays: 30, ensureArchived: { archiver.ensureArchived($0, board: TaskLedger(), openedHere: Self.ownRuns) })
        #expect(store.taskArchive(taskID: "t-new") == nil)
        #expect(exists(journal, id))
        journal.prune(keepingDays: 30, ensureArchived: { archiver.ensureArchived($0, board: TaskLedger(), openedHere: Self.earlierRuns) })
        #expect(store.taskArchive(taskID: "t-new")?.outcome == .interrupted)
        #expect(!exists(journal, id))
    }

    @Test("卡没走到结束、记录已有收尾行:照记录补;卡没结束、上次进程开的没收尾行:补「进程中断」")
    func unfinishedCardFollowsJournal() async throws {
        let journal = makeJournal()
        try await writeTaskRun(journal, id: "20200101-100000-000001", taskID: "t-ended", end: .init(result: "completed", conclusion: "做完了"))
        try await writeTaskRun(journal, id: "20200101-100000-000002", taskID: "t-old", end: nil)
        let board = TaskLedger()
        for (seq, taskID) in [(1, "t-ended"), (2, "t-old")] {
            try board.apply(TaskBoardEvent(seq: seq, type: "task.desktop", subject: taskID, source: "main", recordedAt: 1,
                                           body: Data(#"{"instruction":"还在跑"}"#.utf8)))
        }
        let store = makeStore()
        let archiver = MemoryArchiver(store: store)
        journal.prune(keepingDays: 30, ensureArchived: { archiver.ensureArchived($0, board: board, openedHere: Self.earlierRuns) })
        #expect(store.taskArchive(taskID: "t-ended")?.conclusion == "做完了")
        #expect(store.taskArchive(taskID: "t-old")?.outcome == .interrupted)
        #expect(!exists(journal, "20200101-100000-000001") && !exists(journal, "20200101-100000-000002"))
    }

    @Test("卡没结束、运行是本进程开的:有收尾行也当在跑,不补不删(卡随后走到结束,由跟随看板那条路写)")
    func ownRunWithEndLeftAlone() async throws {
        let journal = makeJournal()
        let id = "20200101-100000-000001"
        try await writeTaskRun(journal, id: id, taskID: "t-own", end: .init(result: "completed", conclusion: "做完了"))
        let board = TaskLedger()
        try board.apply(TaskBoardEvent(seq: 1, type: "task.desktop", subject: "t-own", source: "main", recordedAt: 1,
                                       body: Data(#"{"instruction":"还在跑"}"#.utf8)))
        let store = makeStore()
        journal.prune(keepingDays: 30, ensureArchived: { MemoryArchiver(store: store).ensureArchived($0, board: board, openedHere: { $0 == id }) })
        #expect(store.taskArchive(taskID: "t-own") == nil)
        #expect(exists(journal, id))
    }

    @Test("本进程开的运行已收尾、看板上没有这张卡:照记录补(没有卡就没有跟随看板那条路会写它),记录照删")
    func ownRunWithEndNoCardWritten() async throws {
        let journal = makeJournal()
        let id = "20200101-100000-000001"
        try await writeTaskRun(journal, id: id, taskID: "t-own", end: .init(result: "completed", conclusion: "做完了"))
        let store = makeStore()
        journal.prune(keepingDays: 30, ensureArchived: {
            MemoryArchiver(store: store).ensureArchived($0, board: TaskLedger(), openedHere: { $0 == id })
        })
        #expect(store.taskArchive(taskID: "t-own")?.conclusion == "做完了")
        #expect(!exists(journal, id))
    }

    @Test("本进程开的运行没收尾、看板上也没有卡:当在跑,不补不删")
    func ownRunWithoutEndNoCardLeftAlone() async throws {
        let journal = makeJournal()
        let id = "20200101-100000-000002"
        try await writeTaskRun(journal, id: id, taskID: "t-own2", end: nil)
        let store = makeStore()
        journal.prune(keepingDays: 30, ensureArchived: {
            MemoryArchiver(store: store).ensureArchived($0, board: TaskLedger(), openedHere: { $0 == id })
        })
        #expect(store.taskArchive(taskID: "t-own2") == nil)
        #expect(exists(journal, id))
    }

    @Test("对账这次什么都没写,也把串行队列先前写的刷到盘上")
    func reconcileAlwaysFlushes() throws {
        let store = makeStore()
        try store.archiveTask(TaskArchive(taskID: "t-earlier", kind: "desktop", instruction: "x", outcome: .completed,
                                          conclusion: "好", steps: []))
        #expect(!store.pendingFlush.files.isEmpty)
        let unarchived = MemoryArchiver(store: store).ensureArchived({ _ in ArchiveSources(taskRuns: [], checkpoints: []) },
                                                                     board: TaskLedger(), openedHere: Self.ownRuns)
        #expect(unarchived.isEmpty)
        #expect(store.pendingFlush.files.isEmpty && store.pendingFlush.directories.isEmpty)
    }

    @Test("对账补了档案、刷盘却有打不开的:补过的会话记录这次留着不删,记警告")
    func unflushedKeepsJournal() async throws {
        let journal = makeJournal()
        let id = "20200101-100000-000003"
        try await writeTaskRun(journal, id: id, taskID: "t-old", end: .init(result: "completed", conclusion: "做完了"))
        let store = makeStore()
        try store.saveCheckpoint(CheckpointArchive(text: "稿", journalID: "20200101-090000-000009", ledgerSeq: 3, recordedAt: Date()))
        let stuck = try #require(store.pendingFlush.files.first)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: stuck)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: stuck) }
        let warnings = WarningSink()
        journal.prune(keepingDays: 30, ensureArchived: {
            MemoryArchiver(store: store, warn: { warnings.add($0) }).ensureArchived($0, board: TaskLedger(), openedHere: Self.ownRuns)
        })
        #expect(store.taskArchive(taskID: "t-old") != nil)
        #expect(exists(journal, id))
        #expect(warnings.all.contains { $0.contains(stuck) })
    }

    @Test("检查点出处没有会话记录段:记警告,照样存")
    func checkpointWithoutJournalWarns() {
        let store = makeStore()
        let warnings = WarningSink()
        let archiver = MemoryArchiver(store: store, warn: { warnings.add($0) })
        let unarchived = archiver.ensureArchived({ _ in
            ArchiveSources(taskRuns: [], checkpoints: [CheckpointRecord(journalID: nil, ledgerSeq: 7, text: "x", recordedAt: Date())])
        }, board: TaskLedger(), openedHere: Self.ownRuns)
        #expect(unarchived.isEmpty)
        #expect(store.hasCheckpoint(journalID: nil, ledgerSeq: 7))
        #expect(warnings.all.count == 1 && warnings.all.first?.contains("#7") == true)
    }

    final class WarningSink: @unchecked Sendable {
        private let lock = NSLock()
        private var list: [String] = []
        func add(_ text: String) { lock.withLock { list.append(text) } }
        var all: [String] { lock.withLock { list } }
    }
}
