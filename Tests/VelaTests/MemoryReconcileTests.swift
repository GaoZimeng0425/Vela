import AgentCore
import Foundation
import SessionCore
import Testing
@testable import Memory
@testable import Session
@testable import TaskBoard
@testable import Vela

/// 清理前对账的组装根一侧(ADR-0024 4.9 第 9 条;第 6 节第 7 步验收):手动删掉的档案、检查点存档先补回,旧记录才删;
/// 补不进的,这次不删。
/// 会话侧按 ADR-0033(第 11.1 节第 11 条):清理按会话文件的修改时间算;活着的会话(本进程还在写的)清理根本不列进来,
/// 交给对账的都是不活着的会话,照会话日志补档案,「本进程开的」这个判定没有了。
@Suite("记忆·清理前对账", .timeLimit(.minutes(1)))
struct MemoryReconcileTests {
    private func makeStore() -> MemoryStore {
        MemoryStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent("vela-reconcile-\(UUID().uuidString)"))
    }

    /// 一套落盘的会话核心(临时目录)
    private func makeSessions() throws -> (sessions: AgentSessions, root: URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("vela-reconcile-j-\(UUID().uuidString)")
        return (try AgentSessions(root: root) { _ in }, root)
    }

    /// 会话文件的路径(一场一个文件)
    private func file(_ root: URL, _ id: String) -> URL {
        root.appendingPathComponent("\(id).jsonl")
    }

    private func age(_ root: URL, _ id: String, days: Double = 40) throws {
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-days * 86_400)],
                                              ofItemAtPath: file(root, id).path)
    }

    private func exists(_ root: URL, _ id: String) -> Bool {
        FileManager.default.fileExists(atPath: file(root, id).path)
    }

    /// 一次工具调用与其结果
    private func toolStep(_ session: SessionLog, callID: String, name: String, detail: String) throws {
        try session.append(.toolCall(ToolCallData(turn: 1, step: 1, callId: callID, name: name, arguments: "{}")))
        try session.append(.toolResult(ToolResultData(turn: 1, step: 1, message: ToolResultMessage(
            id: "r-\(callID)", content: [.text(TextBlock(text: detail))],
            source: ToolMessageSource(callId: callID), toolCallId: callID))), surfaceOp: .append)
    }

    /// 写一份 40 天前的干活 Agent 会话(开场任务说明 + 一步,`end` 为 nil = 没有收尾记录,即进程中途退出)。
    /// `keeping: true` = 会话还活着(本进程还在写):落盘但不 retire
    @discardableResult
    private func writeTaskRun(_ sessions: AgentSessions, root: URL, id: String, taskID: String,
                              instruction: String = "扫下载文件夹", end: TaskRunEnd?, keeping: Bool = false) async throws -> SessionLog {
        let session = try sessions.store.create(id, meta: SessionHeaderMeta(vela: VelaSessionHeader(
            kind: AgentSessions.taskKind, taskRun: TaskRunHeader(taskID: taskID, profile: "desktop", triggerSeq: 3, rootSeq: 1))))
        try session.append(.userMessage(UserMessage(id: "opening", content: [.text(TextBlock(text: "〔任务 \(taskID) · desktop〕\n\(instruction)"))],
                                                    source: .user)), surfaceOp: .append)
        try toolStep(session, callID: "c1", name: "run_script", detail: "列出了 7 个文件")
        if let end {
            try session.append(.plugin(PluginRecord(type: VelaRecordType.taskRunEnd.rawValue,
                                                    data: try JSONDecoder().decode(SessionCore.JSONValue.self,
                                                                                   from: JSONEncoder().encode(end)))))
        }
        try await sessions.store.flush(session)
        if keeping {
            // 文件照旧按龄(一场长跑的任务,文件可以很旧);活着这件事由登记处说了算
            try age(root, id)
        } else {
            await sessions.retire(session)
            try age(root, id)
        }
        return session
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
        let (sessions, root) = try makeSessions()
        let id = "20200101-100000-000001"
        try await writeTaskRun(sessions, root: root, id: id, taskID: "t-1", end: TaskRunEnd(result: "completed", conclusion: "7 个"))
        let order = OrderProbe()
        await sessions.prune(keepingDays: 30, ensureArchived: { collect in
            let unarchived = archiver.ensureArchived(collect, board: board)
            // 对完账、还没删:档案已补回,记录还在
            order.note(archived: store.taskArchive(taskID: "t-1") != nil,
                       stillOnDisk: FileManager.default.fileExists(atPath: file(root, id).path))
            return unarchived
        })
        #expect(order.seen == [.init(archived: true, stillOnDisk: true)])
        // 补回的是照卡写的那份(卡上有派出时刻,会话日志里没有)
        #expect(store.taskArchive(taskID: "t-1")?.conclusion == "7 个")
        #expect(store.taskArchive(taskID: "t-1")?.dispatchedAt != nil)
        #expect(!exists(root, id))
    }

    final class OrderProbe: @unchecked Sendable {
        struct Seen: Equatable { let archived: Bool; let stillOnDisk: Bool }
        private let lock = NSLock()
        private var list: [Seen] = []
        func note(archived: Bool, stillOnDisk: Bool) { lock.withLock { list.append(Seen(archived: archived, stillOnDisk: stillOnDisk)) } }
        var seen: [Seen] { lock.withLock { list } }
    }

    @Test("看板上没有这张卡:照会话日志补——收尾记录给结局与结论;没有收尾记录的写「无(进程中断)」;密钥照样抹掉")
    func restoredFromJournal() async throws {
        let store = makeStore()
        let (sessions, root) = try makeSessions()
        try await writeTaskRun(sessions, root: root, id: "20200101-100000-000001", taskID: "t-done",
                               instruction: "用 sk-proj-abcdefghijklmnopqrstuvwxyz0123456789 调接口",
                               end: TaskRunEnd(result: "completed", conclusion: "调通了", noticesRead: 1, unreadNotices: ["x"]))
        try await writeTaskRun(sessions, root: root, id: "20200101-100000-000002", taskID: "t-crash", end: nil)
        try await writeTaskRun(sessions, root: root, id: "20200101-100000-000003", taskID: "t-stop",
                               end: TaskRunEnd(result: "failed", failureReason: "stopped"))
        let archiver = MemoryArchiver(store: store)
        await sessions.prune(keepingDays: 30, ensureArchived: { archiver.ensureArchived($0, board: TaskLedger()) })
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
        for n in 1...3 { #expect(!exists(root, "20200101-100000-0000\(n)")) }
    }

    @Test("本进程还在写的运行(会话活着):清理根本不列进来,不补「进程中断」,这份记录这次也不删(ADR-0033 第 11.1 节第 11 条);补不进记忆的同样不删")
    func inFlightAndFailuresKept() async throws {
        let (sessions, root) = try makeSessions()
        let id = "20200101-100000-000001"
        // 会话活着:落盘、文件按龄,但没 retire
        _ = try await writeTaskRun(sessions, root: root, id: id, taskID: "t-run", end: nil, keeping: true)
        let board = TaskLedger()
        try board.apply(TaskBoardEvent(seq: 1, type: "task.desktop", subject: "t-run", source: "main", recordedAt: 1,
                                       body: Data(#"{"instruction":"还在跑"}"#.utf8)))
        let store = makeStore()
        await sessions.prune(keepingDays: 30, ensureArchived: { MemoryArchiver(store: store).ensureArchived($0, board: board) })
        #expect(store.taskArchive(taskID: "t-run") == nil)
        #expect(exists(root, id))

        // 记忆目录的位置被文件占着:补不进,不删
        let blocker = FileManager.default.temporaryDirectory.appendingPathComponent("vela-reconcile-blocked-\(UUID().uuidString)")
        try Data("x".utf8).write(to: blocker)
        let blocked = MemoryArchiver(store: MemoryStore(directory: blocker), warn: { _ in })
        let (sessions2, root2) = try makeSessions()
        try await writeTaskRun(sessions2, root: root2, id: "20200101-100000-000002", taskID: "t-2", end: TaskRunEnd(result: "completed"))
        await sessions2.prune(keepingDays: 30, ensureArchived: { blocked.ensureArchived($0, board: TaskLedger()) })
        #expect(exists(root2, "20200101-100000-000002"))
    }

    @Test("手动删掉一份检查点存档再触发清理:要删的旧对话里的检查点先补回,对话才删;最新的那场对话保留(ADR-0033:一场对话一条会话)")
    func deletedCheckpointRestoredBeforePrune() async throws {
        let (sessions, root) = try makeSessions()
        // 旧的一场对话:几句用户的话、一处压缩(检查点盖住它们)、再一句
        let oldID = "20200101-100000-cccccc"
        let oldSession = try sessions.store.create(oldID, meta: SessionHeaderMeta(vela: VelaSessionHeader(kind: AgentSessions.dialogueKind)))
        var covered: [SessionSeq] = []
        for text in ["用户说:「1」", "用户说:「2」", "用户说:「3」", "用户说:「4」"] {
            let event = try oldSession.append(.userMessage(UserMessage(id: UUID().uuidString, content: [.text(TextBlock(text: text))], source: .user)),
                                              surfaceOp: .append)
            covered.append(event.seq)
        }
        // 检查点那条事件的序号从压缩事件摆出来的位置来(上一场:4 句用户的话 + start + summary 之后)
        let checkpoint = try compact(oldSession, covering: covered, checkpoint: "〔检查点〕\n## 6. 当前工作\n第 7 号")
        let checkpointSeq = checkpoint.seq.value
        try oldSession.append(.userMessage(UserMessage(id: UUID().uuidString, content: [.text(TextBlock(text: "用户说:「9」"))], source: .user)),
                              surfaceOp: .append)
        try await sessions.store.flush(oldSession)
        await sessions.retire(oldSession)
        try age(root, oldID)
        // 最新的一场对话(比上一场晚落盘):也有一处压缩,按龄同样超期,但最新一场不删
        let latestID = "20200102-100000-cccccc"
        let latest = try sessions.store.create(latestID, meta: SessionHeaderMeta(vela: VelaSessionHeader(kind: AgentSessions.dialogueKind)))
        var latestCovered: [SessionSeq] = []
        for text in ["用户说:「10」", "用户说:「12」"] {
            let event = try latest.append(.userMessage(UserMessage(id: UUID().uuidString, content: [.text(TextBlock(text: text))], source: .user)),
                                          surfaceOp: .append)
            latestCovered.append(event.seq)
        }
        _ = try compact(latest, covering: latestCovered, checkpoint: "〔检查点〕\n## 6. 当前工作\n第 5 号")
        try latest.append(.userMessage(UserMessage(id: UUID().uuidString, content: [.text(TextBlock(text: "用户说:「14」"))], source: .user)),
                         surfaceOp: .append)
        try await sessions.store.flush(latest)
        await sessions.retire(latest)
        try age(root, latestID)

        let store = makeStore()
        let archiver = MemoryArchiver(store: store)
        // 当时存过一份,用户手删了
        #expect(archiver.saveCheckpoint(CheckpointRecord(journalID: oldID, ledgerSeq: checkpointSeq, text: "旧", recordedAt: Date())))
        try FileManager.default.removeItem(at: store.directory.appendingPathComponent("checkpoints"))
        #expect(!store.hasCheckpoint(journalID: oldID, ledgerSeq: checkpointSeq))
        await sessions.prune(keepingDays: 30, ensureArchived: { archiver.ensureArchived($0, board: TaskLedger()) })
        #expect(store.hasCheckpoint(journalID: oldID, ledgerSeq: checkpointSeq))
        #expect(store.entries().first { $0.kind == .checkpointArchive }?.line == "第 7 号")
        #expect([oldID, latestID].map { exists(root, $0) } == [false, true])
    }

    /// 一处成功的压缩:开始、摘要、检查点(盖住 `covering` 那些事件的 surface 节点)、结束;交回检查点那条事件
    @discardableResult
    private func compact(_ session: SessionLog, covering: [SessionSeq], checkpoint: String) throws -> SessionEvent {
        let start = try session.append(.compactionStart(CompactionStartData(compactionId: "c")))
        let summary = try session.append(.compactionSummary(CompactionSummaryData(
            compactionId: "c", summary: [.text(TextBlock(text: "稿"))],
            shadowedRange: ShadowedRange(start: covering[0], end: covering[covering.count - 1]),
            shadowedSeqs: covering, shadowedTokenCount: 900, provider: "p", model: "glm")))
        let checkpointEvent = try session.append(.userMessage(UserMessage(id: UUID().uuidString,
                                                                          content: [.text(TextBlock(text: checkpoint))], source: .user)),
                                                surfaceOp: .replace(startSeq: covering[0], endSeq: covering[covering.count - 1]),
                                                sourceEventSeqs: [start.seq, summary.seq] + covering)
        try session.append(.compactionEnd(CompactionEndData(compactionId: "c")))
        return checkpointEvent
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
        let (sessions, root) = try makeSessions()
        let id = "20200101-100000-000001"
        try await writeTaskRun(sessions, root: root, id: id, taskID: "t-1", end: TaskRunEnd(result: "completed", conclusion: "7 个"))
        let order = OrderProbe()
        await sessions.prune(keepingDays: 30, ensureArchived: { collect in
            let unarchived = archiver.ensureArchived(collect, board: board)
            order.note(archived: store.hasCompleteTaskArchive(taskID: "t-1"),
                       stillOnDisk: FileManager.default.fileExists(atPath: file(root, id).path))
            return unarchived
        })
        #expect(order.seen == [.init(archived: true, stillOnDisk: true)])
        // 读回取写全的那节(补写的,带「原文」一行)
        #expect(store.entry(id: "t-1")?.body.contains("\n原文") == true)
        #expect(!exists(root, id))
    }

    @Test("一处判定:会话活着(本进程还在写)→ 当在跑不补不删;同一份记录、进程退出后(不再活着)→ 补「进程中断」(ADR-0033 第 11.1 节第 11 条)")
    func launchTimeDecidesInterrupted() async throws {
        let (sessions, root) = try makeSessions()
        let id = "20200101-100000-000001"
        let live = try await writeTaskRun(sessions, root: root, id: id, taskID: "t-new", end: nil, keeping: true)
        let store = makeStore()
        let archiver = MemoryArchiver(store: store)
        await sessions.prune(keepingDays: 30, ensureArchived: { archiver.ensureArchived($0, board: TaskLedger()) })
        #expect(store.taskArchive(taskID: "t-new") == nil)
        #expect(exists(root, id))
        // 模拟进程退出:会话不再活着,同一份记录这回照会话日志补
        await sessions.retire(live)
        await sessions.prune(keepingDays: 30, ensureArchived: { archiver.ensureArchived($0, board: TaskLedger()) })
        #expect(store.taskArchive(taskID: "t-new")?.outcome == .interrupted)
        #expect(!exists(root, id))
    }

    @Test("卡没走到结束、记录已有收尾记录:照记录补;卡没结束、也没收尾记录:补「进程中断」")
    func unfinishedCardFollowsJournal() async throws {
        let (sessions, root) = try makeSessions()
        try await writeTaskRun(sessions, root: root, id: "20200101-100000-000001", taskID: "t-ended",
                               end: TaskRunEnd(result: "completed", conclusion: "做完了"))
        try await writeTaskRun(sessions, root: root, id: "20200101-100000-000002", taskID: "t-old", end: nil)
        let board = TaskLedger()
        for (seq, taskID) in [(1, "t-ended"), (2, "t-old")] {
            try board.apply(TaskBoardEvent(seq: seq, type: "task.desktop", subject: taskID, source: "main", recordedAt: 1,
                                           body: Data(#"{"instruction":"还在跑"}"#.utf8)))
        }
        let store = makeStore()
        let archiver = MemoryArchiver(store: store)
        await sessions.prune(keepingDays: 30, ensureArchived: { archiver.ensureArchived($0, board: board) })
        #expect(store.taskArchive(taskID: "t-ended")?.conclusion == "做完了")
        #expect(store.taskArchive(taskID: "t-old")?.outcome == .interrupted)
        #expect(!exists(root, "20200101-100000-000001") && !exists(root, "20200101-100000-000002"))
    }

    @Test("会话活着:有收尾记录也当在跑,不补不删(卡随后走到结束,由跟随看板那条路写;ADR-0033 第 11.1 节第 11 条)")
    func ownRunWithEndLeftAlone() async throws {
        let (sessions, root) = try makeSessions()
        let id = "20200101-100000-000001"
        _ = try await writeTaskRun(sessions, root: root, id: id, taskID: "t-own",
                                   end: TaskRunEnd(result: "completed", conclusion: "做完了"), keeping: true)
        let board = TaskLedger()
        try board.apply(TaskBoardEvent(seq: 1, type: "task.desktop", subject: "t-own", source: "main", recordedAt: 1,
                                       body: Data(#"{"instruction":"还在跑"}"#.utf8)))
        let store = makeStore()
        await sessions.prune(keepingDays: 30, ensureArchived: { MemoryArchiver(store: store).ensureArchived($0, board: board) })
        #expect(store.taskArchive(taskID: "t-own") == nil)
        #expect(exists(root, id))
    }

    @Test("运行已收尾、看板上没有这张卡:照记录补(没有卡就没有跟随看板那条路会写它),记录照删")
    func ownRunWithEndNoCardWritten() async throws {
        let (sessions, root) = try makeSessions()
        let id = "20200101-100000-000001"
        try await writeTaskRun(sessions, root: root, id: id, taskID: "t-own", end: TaskRunEnd(result: "completed", conclusion: "做完了"))
        let store = makeStore()
        await sessions.prune(keepingDays: 30, ensureArchived: {
            MemoryArchiver(store: store).ensureArchived($0, board: TaskLedger())
        })
        #expect(store.taskArchive(taskID: "t-own")?.conclusion == "做完了")
        #expect(!exists(root, id))
    }

    @Test("会话活着、没收尾记录、看板上也没有卡:当在跑,不补不删(ADR-0033 第 11.1 节第 11 条)")
    func ownRunWithoutEndNoCardLeftAlone() async throws {
        let (sessions, root) = try makeSessions()
        let id = "20200101-100000-000002"
        _ = try await writeTaskRun(sessions, root: root, id: id, taskID: "t-own2", end: nil, keeping: true)
        let store = makeStore()
        await sessions.prune(keepingDays: 30, ensureArchived: {
            MemoryArchiver(store: store).ensureArchived($0, board: TaskLedger())
        })
        #expect(store.taskArchive(taskID: "t-own2") == nil)
        #expect(exists(root, id))
    }

    @Test("对账这次什么都没写,也把串行队列先前写的刷到盘上")
    func reconcileAlwaysFlushes() throws {
        let store = makeStore()
        try store.archiveTask(TaskArchive(taskID: "t-earlier", kind: "desktop", instruction: "x", outcome: .completed,
                                          conclusion: "好", steps: []))
        #expect(!store.pendingFlush.files.isEmpty)
        let unarchived = MemoryArchiver(store: store).ensureArchived({ _ in ArchiveSources(taskRuns: [], checkpoints: []) },
                                                                     board: TaskLedger())
        #expect(unarchived.isEmpty)
        #expect(store.pendingFlush.files.isEmpty && store.pendingFlush.directories.isEmpty)
    }

    @Test("对账补了档案、刷盘却有打不开的:补过的会话记录这次留着不删,记警告")
    func unflushedKeepsJournal() async throws {
        let (sessions, root) = try makeSessions()
        let id = "20200101-100000-000003"
        try await writeTaskRun(sessions, root: root, id: id, taskID: "t-old", end: TaskRunEnd(result: "completed", conclusion: "做完了"))
        let store = makeStore()
        try store.saveCheckpoint(CheckpointArchive(text: "稿", journalID: "20200101-090000-000009", ledgerSeq: 3, recordedAt: Date()))
        let stuck = try #require(store.pendingFlush.files.first)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: stuck)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: stuck) }
        let warnings = WarningSink()
        await sessions.prune(keepingDays: 30, ensureArchived: {
            MemoryArchiver(store: store, warn: { warnings.add($0) }).ensureArchived($0, board: TaskLedger())
        })
        #expect(store.taskArchive(taskID: "t-old") != nil)
        #expect(exists(root, id))
        #expect(warnings.all.contains { $0.contains(stuck) })
    }

    @Test("检查点出处没有会话记录段:记警告,照样存")
    func checkpointWithoutJournalWarns() {
        let store = makeStore()
        let warnings = WarningSink()
        let archiver = MemoryArchiver(store: store, warn: { warnings.add($0) })
        let unarchived = archiver.ensureArchived({ _ in
            ArchiveSources(taskRuns: [], checkpoints: [CheckpointRecord(journalID: nil, ledgerSeq: 7, text: "x", recordedAt: Date())])
        }, board: TaskLedger())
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
