import Foundation
import Testing
import AgentCore
@testable import Session

/// 清理前对账(ADR-0024 4.9 第 9 条「先补后删」):`prune` 动手之前交出还在盘上的每份干活 Agent 会话记录与要删旧段里的每个检查点,
/// 调用方补不进的那些文件这次不删。
@Suite("会话记录·清理前对账", .timeLimit(.minutes(1)))
struct SessionJournalArchiveTests {
    /// 记下交来的原料、交来那一刻文件在不在;返回预先给定的「没补进」清单
    final class Collector: @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [ArchiveSources] = []
        private var presence: [String: Bool] = [:]
        let journal: SessionJournal
        let watch: [String]
        let failing: Set<String>
        /// 还要原料的任务号;nil = 都要
        let needed: Set<String>?
        init(_ journal: SessionJournal, watch: [String], failing: Set<String> = [], needed: Set<String>? = nil) {
            self.journal = journal
            self.watch = watch
            self.failing = failing
            self.needed = needed
        }
        func ensure(_ collect: ArchiveCollector) -> Set<String> {
            let sources = collect { needed?.contains($0) ?? true }
            lock.withLock {
                seen.append(sources)
                for id in watch { presence[id] = FileManager.default.fileExists(atPath: journal.fileURL(for: id).path) }
            }
            return failing
        }
        var sources: [ArchiveSources] { lock.withLock { seen } }
        var presentWhenAsked: [String: Bool] { lock.withLock { presence } }
    }

    private func age(_ journal: SessionJournal, _ id: String, days: Double) throws {
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-days * 86_400)],
                                              ofItemAtPath: journal.fileURL(for: id).path)
    }

    private func exists(_ journal: SessionJournal, _ id: String) -> Bool {
        FileManager.default.fileExists(atPath: journal.fileURL(for: id).path)
    }

    /// 写一份干活 Agent 的会话记录:开场、首条任务说明、执行过的一步、补配对的「未执行」(没有耗时)、可选的收尾行
    private func writeTaskRun(_ journal: SessionJournal, id: String, taskID: String, ended: Bool, ageDays: Double) async throws {
        let tape = SessionTape(id: id, journal: journal, now: Date.init)
        await tape.record(.sessionStart(.init(kind: .task, model: "glm",
                                              taskRun: .init(taskID: taskID, profile: "desktop", triggerSeq: 3, rootSeq: 1))))
        await tape.record(.item(ItemRecord(item: .user("〔任务 \(taskID) · desktop〕\n扫下载文件夹\n只列不删"), ledgerSeq: 1)))
        let calls = [ToolCall(id: "c1", name: "run_script", args: [:]), ToolCall(id: "c2", name: "look", args: [:])]
        await tape.record(.item(ItemRecord(item: .assistant(AssistantMessage(text: "", calls: calls)), ledgerSeq: 2)))
        await tape.record(.item(ItemRecord(item: .toolResult(callID: "c1", name: "run_script", result: .success("列出了 7 个文件\n第二行")),
                                           ms: 120, ledgerSeq: 3)))
        await tape.record(.item(ItemRecord(item: .toolResult(callID: "c2", name: "look",
                                                             result: .failure("未执行:一次只执行一个动作")), ledgerSeq: 4)))
        if ended {
            await tape.record(.sessionEnd(.init(outcome: .done, totalMs: 900,
                                                taskRun: .init(result: "completed", conclusion: "7 个安装包", noticesRead: 1,
                                                               unreadNotices: ["顺便看下大小"]))))
        }
        try age(journal, id, days: ageDays)
    }

    @Test("交出每份干活 Agent 会话记录(不论要不要删):任务说明去掉开头那行、只算执行过的步骤、收尾行原样;没有收尾行为 nil")
    func taskRunSources() async throws {
        let journal = tempLedgerJournal("archive-runs")
        try await writeTaskRun(journal, id: "20200101-100000-000001", taskID: "t-old", ended: true, ageDays: 40)
        try await writeTaskRun(journal, id: "20200101-100000-000002", taskID: "t-crash", ended: false, ageDays: 40)
        try await writeTaskRun(journal, id: "20200101-100000-000003", taskID: "t-new", ended: true, ageDays: 1)
        let collector = Collector(journal, watch: ["20200101-100000-000001", "20200101-100000-000002"])
        journal.prune(keepingDays: 30, ensureArchived: collector.ensure)
        let runs = try #require(collector.sources.first).taskRuns
        #expect(runs.map(\.taskID) == ["t-old", "t-crash", "t-new"])
        let old = runs[0]
        #expect(old.journalID == "20200101-100000-000001" && old.kind == "desktop")
        #expect(old.instruction == "扫下载文件夹\n只列不删")
        #expect(old.steps == [.init(tool: "run_script", note: "列出了 7 个文件")])
        #expect(old.end == .init(result: "completed", conclusion: "7 个安装包", noticesRead: 1, unreadNotices: ["顺便看下大小"]))
        #expect(old.endedAt != nil)
        #expect(runs[1].end == nil && runs[1].endedAt == nil)
        // 先补后删:交来时要删的还在,对完才删;30 天内的留着
        #expect(collector.presentWhenAsked == ["20200101-100000-000001": true, "20200101-100000-000002": true])
        #expect(!exists(journal, "20200101-100000-000001"))
        #expect(!exists(journal, "20200101-100000-000002"))
        #expect(exists(journal, "20200101-100000-000003"))
    }

    @Test("补不进的那份这次不删(连同附件目录),其余照删;不接对账照旧删")
    func unarchivedKept() async throws {
        let journal = tempLedgerJournal("archive-keep")
        try await writeTaskRun(journal, id: "20200101-100000-000001", taskID: "t-1", ended: true, ageDays: 40)
        try await writeTaskRun(journal, id: "20200101-100000-000002", taskID: "t-2", ended: true, ageDays: 40)
        let attachments = journal.directory.appendingPathComponent("20200101-100000-000002")
        try FileManager.default.createDirectory(at: attachments, withIntermediateDirectories: true)
        let collector = Collector(journal, watch: [], failing: ["20200101-100000-000002"])
        journal.prune(keepingDays: 30, ensureArchived: collector.ensure)
        #expect(!exists(journal, "20200101-100000-000001"))
        #expect(exists(journal, "20200101-100000-000002"))
        #expect(FileManager.default.fileExists(atPath: attachments.path))
        journal.prune(keepingDays: 30)
        #expect(!exists(journal, "20200101-100000-000002"))
    }

    private static func user(_ n: Int) -> LedgerEntry { LedgerEntry(seq: n, kind: .item(.user("用户说:「\(n)」"), .append)) }

    @Test("交出要删的主 Agent 旧段里的检查点(出处 = 段 + 账序号),不删的段里的不交;补不进的段这次不删")
    func checkpointSources() async throws {
        let journal = tempLedgerJournal("archive-checkpoints")
        // A(#1–#4,被检查点盖住)、B(检查点 #7 + #9)、C(检查点 #12 盖住 #7、#9 + #14):A、B 可删,C 是最新一段
        let a = (1...4).map(Self.user)
        func compaction(_ start: Int, _ covered: [Int], floor: Int) -> [LedgerEntry] {
            [LedgerEntry(seq: start, kind: .compactionStart(CompactionStart(reason: .stepBoundary))),
             LedgerEntry(seq: start + 1, kind: .compactionSummary(CompactionSummary(covered: covered, model: "glm", draft: "稿"))),
             LedgerEntry(seq: start + 2, kind: .item(.user("〔检查点 \(start + 2)〕"),
                                                     .replace(firstSeq: covered[0], lastSeq: covered.last!, anchorSeq: 1, summarySeq: start + 1))),
             LedgerEntry(seq: start + 3, kind: .compactionEnd(CompactionEnd(viewFloorSeq: floor)))]
        }
        let b = compaction(5, [1, 2, 3, 4], floor: 6) + [Self.user(9)]
        let c = compaction(10, [7, 9], floor: 11) + [Self.user(14)]
        var ids: [String] = []
        for (index, entries) in [a, b, c].enumerated() {
            let id = String(format: "202001%02d-100000-aaaaaa", index + 1)
            _ = await writeAgentSession(journal, id: id, continues: ids.last, entries.map(JournalEntry.ledger))
            try age(journal, id, days: 40)
            ids.append(id)
        }
        let collector = Collector(journal, watch: ids)
        journal.prune(keepingDays: 30, ensureArchived: collector.ensure)
        let checkpoints = try #require(collector.sources.first).checkpoints
        #expect(checkpoints.map { "\($0.journalID ?? "-") #\($0.ledgerSeq) \($0.text)" } == ["\(ids[1]) #7 〔检查点 7〕"])
        #expect(collector.presentWhenAsked == [ids[0]: true, ids[1]: true, ids[2]: true])
        #expect(ids.map { exists(journal, $0) } == [false, false, true])

        // 同样的链,检查点那段补不进:它这次不删
        let journal2 = tempLedgerJournal("archive-checkpoints-keep")
        var ids2: [String] = []
        for (index, entries) in [a, b, c].enumerated() {
            let id = String(format: "202001%02d-100000-bbbbbb", index + 1)
            _ = await writeAgentSession(journal2, id: id, continues: ids2.last, entries.map(JournalEntry.ledger))
            try age(journal2, id, days: 40)
            ids2.append(id)
        }
        journal2.prune(keepingDays: 30, ensureArchived: Collector(journal2, watch: [], failing: [ids2[1]]).ensure)
        #expect(ids2.map { exists(journal2, $0) } == [false, true, true])
    }

    @Test("两段式:只整份读调用方还要的干活 Agent 记录(开场行上的任务号);不要的不交,照常删")
    func onlyNeededRunsRead() async throws {
        let journal = tempLedgerJournal("archive-needs")
        try await writeTaskRun(journal, id: "20200101-100000-000001", taskID: "t-have", ended: true, ageDays: 40)
        try await writeTaskRun(journal, id: "20200101-100000-000002", taskID: "t-miss", ended: true, ageDays: 40)
        let collector = Collector(journal, watch: [], needed: ["t-miss"])
        journal.prune(keepingDays: 30, ensureArchived: collector.ensure)
        let sources = try #require(collector.sources.first)
        #expect(sources.taskRuns.map(\.taskID) == ["t-miss"])
        #expect(sources.unreadable.isEmpty)
        #expect(!exists(journal, "20200101-100000-000001") && !exists(journal, "20200101-100000-000002"))
    }

    @Test("尾部半个 UTF-8 字符(进程退出时没写完)不连累整份:容错解码,只丢那一行,照常交出原料")
    func truncatedTailStillReadable() async throws {
        let journal = tempLedgerJournal("archive-utf8")
        let id = "20200101-100000-000001"
        try await writeTaskRun(journal, id: id, taskID: "t-cut", ended: true, ageDays: 40)
        let handle = try FileHandle(forWritingTo: journal.fileURL(for: id))
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(#"{"ts":"中"#.utf8).dropLast(1))
        try handle.close()
        try age(journal, id, days: 40)
        #expect(try SessionJournal.readLines(journal.fileURL(for: id)).count == 6)
        let collector = Collector(journal, watch: [])
        journal.prune(keepingDays: 30, ensureArchived: collector.ensure)
        let sources = try #require(collector.sources.first)
        #expect(sources.taskRuns.map(\.taskID) == ["t-cut"] && sources.taskRuns.first?.end != nil)
        #expect(sources.unreadable.isEmpty)
        #expect(!exists(journal, id))
    }

    @Test("要删却读不出原料的(开场行读不出)交回、这次不删;超过两倍保留期才放弃照删;不接对账照旧删")
    func unreadableHeldUntilGiveUp() throws {
        let journal = tempLedgerJournal("archive-unreadable")
        try FileManager.default.createDirectory(at: journal.directory, withIntermediateDirectories: true)
        let young = "20200101-100000-000001", old = "20200101-100000-000002", fresh = "20200101-100000-000003"
        for id in [young, old, fresh] { try Data([0xFF, 0xFE, 0x0A]).write(to: journal.fileURL(for: id)) }
        try age(journal, young, days: 40)
        try age(journal, old, days: 61)
        let collector = Collector(journal, watch: [])
        journal.prune(keepingDays: 30, ensureArchived: collector.ensure)
        // 30 天内的不在要删之列,不算读不出
        #expect(try #require(collector.sources.first).unreadable == [young, old])
        #expect(exists(journal, young) && !exists(journal, old) && exists(journal, fresh))
        journal.prune(keepingDays: 30)
        #expect(!exists(journal, young))
    }

    @Test("主链中间段补不进:更旧的段照删、它成孤段留着;再读链读到它为止,下次清理补进后照删")
    func orphanSegmentThenPruned() async throws {
        let journal = tempLedgerJournal("archive-orphan")
        let a = (1...4).map(Self.user)
        func compaction(_ start: Int, _ covered: [Int], floor: Int) -> [LedgerEntry] {
            [LedgerEntry(seq: start, kind: .compactionStart(CompactionStart(reason: .stepBoundary))),
             LedgerEntry(seq: start + 1, kind: .compactionSummary(CompactionSummary(covered: covered, model: "glm", draft: "稿"))),
             LedgerEntry(seq: start + 2, kind: .item(.user("〔检查点 \(start + 2)〕"),
                                                     .replace(firstSeq: covered[0], lastSeq: covered.last!, anchorSeq: 1, summarySeq: start + 1))),
             LedgerEntry(seq: start + 3, kind: .compactionEnd(CompactionEnd(viewFloorSeq: floor)))]
        }
        let segments = [a, compaction(5, [1, 2, 3, 4], floor: 6) + [Self.user(9)], compaction(10, [7, 9], floor: 11) + [Self.user(14)]]
        var ids: [String] = []
        for (index, entries) in segments.enumerated() {
            let id = String(format: "202001%02d-100000-dddddd", index + 1)
            _ = await writeAgentSession(journal, id: id, continues: ids.last, entries.map(JournalEntry.ledger))
            try age(journal, id, days: 40)
            ids.append(id)
        }
        journal.prune(keepingDays: 30, ensureArchived: Collector(journal, watch: [], failing: [ids[1]]).ensure)
        #expect(ids.map { exists(journal, $0) } == [false, true, true])
        // 再读链:前一段读不出即到链头,孤段照样读进来
        let load = try #require(journal.loadMainLedger(neededOnly: false))
        #expect(load.segments.map(\.id) == [ids[1], ids[2]])
        #expect(journal.restoreLedger(from: load).conversation.entries.last?.seq == 14)
        // 下次清理补进了:孤段照删
        let collector = Collector(journal, watch: [])
        journal.prune(keepingDays: 30, ensureArchived: collector.ensure)
        #expect(collector.sources.first?.checkpoints.map(\.ledgerSeq) == [7])
        #expect(ids.map { exists(journal, $0) } == [false, false, true])
    }

    @Test("本进程开的记录:journal 发过号的(拷贝共用),外来的、上次进程的不算")
    func openedHere() async {
        let journal = tempLedgerJournal("opened-here")
        let copy = journal
        let tape = await journal.open(.init(kind: .task))
        #expect(copy.isOpenedHere(tape.id))
        #expect(!journal.isOpenedHere("20200101-100000-000001"))
        #expect(!SessionJournal(directory: journal.directory).isOpenedHere(tape.id))
    }

    @Test("外来的 id(../../x 这类)不读盘:按任务号取记录为 nil、记录状况当作不在——哪怕那条路径上真有一份读得出的记录")
    func malformedIDNotRead() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("vela-archive-id-\(UUID().uuidString)")
        let journal = SessionJournal(directory: root.appendingPathComponent("a/b"))
        try await writeTaskRun(journal, id: "20261201-100000-aaaaaa", taskID: "t-1", ended: true, ageDays: 0)
        #expect(journal.taskRun(journalID: "20261201-100000-aaaaaa") != nil)  // 对照:正常 id 读得出
        #expect(journal.segmentState(id: "20261201-100000-aaaaaa") == .readable)

        // 把同一份记录放到 a/b/../../x.jsonl(= 根下 x.jsonl)上
        let outside = journal.fileURL(for: "../../x").standardizedFileURL
        #expect(outside == root.appendingPathComponent("x.jsonl").standardizedFileURL)
        try FileManager.default.copyItem(at: journal.fileURL(for: "20261201-100000-aaaaaa"), to: outside)
        #expect(journal.taskRun(journalID: "../../x") == nil)
        #expect(journal.segmentState(id: "../../x") == .missing)
    }
}
