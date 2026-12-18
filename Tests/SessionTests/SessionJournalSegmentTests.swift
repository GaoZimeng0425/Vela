import Foundation
import Testing
import AgentCore
@testable import Session

/// 主 Agent 记录的分段清理(ADR-0024 4.8 第 8 条):30 天没写过、段里没有仍在模型视图里的条目、不是最新一段,
/// 三条都满足才删,且只从最旧的段删起;删段前后折叠出的模型视图逐条相同。保留下界(视图下界,并上视图下界之后的回复
/// 引用到的最小序号;单次计算)所在的段及之后的都留:视图下界之后的回复都能逐字复原,更早的只剩检查点。
@Suite("会话记录·分段清理", .timeLimit(.minutes(1)))
struct SessionJournalSegmentTests {
    private static func user(_ n: Int) -> LedgerEntry { LedgerEntry(seq: n, kind: .item(.user("用户说:「\(n)」"), .append)) }
    private static let request = RequestConfig(system: "sys", tools: [], model: "glm")

    private static func compaction(start: Int, covering covered: [Int], floor: Int) -> [LedgerEntry] {
        [
            LedgerEntry(seq: start, kind: .compactionStart(CompactionStart(reason: .stepBoundary))),
            LedgerEntry(seq: start + 1, kind: .compactionSummary(CompactionSummary(covered: covered, model: "glm", draft: "稿"))),
            LedgerEntry(seq: start + 2, kind: .item(.user("〔检查点 \(start)〕"),
                                                    .replace(firstSeq: covered[0], lastSeq: covered[covered.count - 1],
                                                             anchorSeq: 1, summarySeq: start + 1))),
            LedgerEntry(seq: start + 3, kind: .compactionEnd(CompactionEnd(viewFloorSeq: floor))),
        ]
    }

    private static func reply(_ seq: Int, request: Int, sent: [Int]) -> [LedgerEntry] {
        [LedgerEntry(seq: seq, kind: .item(.assistant(AssistantMessage(text: "回 \(seq)")), .append),
                     requestStamp: RequestStamp(requestSeq: request, sentSeqs: sent, runtimeContext: "<vela:ctx>\(seq)</vela:ctx>"))]
    }

    /// 写一条链(段按给定顺序从旧到新);`ageDays` 给每段设修改时间。交回各段 id。
    private func writeChain(_ journal: SessionJournal, _ segments: [(entries: [LedgerEntry], ageDays: Double)]) async throws -> [String] {
        var ids: [String] = []
        for (index, segment) in segments.enumerated() {
            let id = String(format: "202001%02d-100000-aaaaaa", index + 1)
            _ = await writeAgentSession(journal, id: id, continues: ids.last, segment.entries.map(JournalEntry.ledger))
            let date = Date().addingTimeInterval(-segment.ageDays * 86_400)
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: journal.fileURL(for: id).path)
            ids.append(id)
        }
        return ids
    }

    private func exists(_ journal: SessionJournal, _ id: String) -> Bool {
        FileManager.default.fileExists(atPath: journal.fileURL(for: id).path)
    }

    /// 两次压缩的一条链:A(#1–#4,被检查点一盖住)、B(#5 用户话、#6 回复——当时发出 A 的 #1–#5;保留尾部,后被检查点二盖住)、
    /// C(检查点一 + 回复 #12 发出 [9,5,6] + #13)、D(检查点二 + #18 + 重记的请求配置 #19 + 回复 #20 发出 [16,18])。
    /// 引用一段接一段往前:D 的回复引用 D、C 的回复引用 B、B 的回复引用 A——只按视图下界之后的回复算,A、B、C 照样可删。
    private func twoCompactions(ages: [Double]) -> [(entries: [LedgerEntry], ageDays: Double)] {
        let a = (1...4).map(Self.user)
        let b = [Self.user(5)] + Self.reply(6, request: 1, sent: [1, 2, 3, 4, 5])
        let c = Self.compaction(start: 7, covering: [1, 2, 3, 4], floor: 5)
            + [LedgerEntry(seq: 11, kind: .request(Self.request))] + Self.reply(12, request: 11, sent: [9, 5, 6])
            + [Self.user(13)]
        let d = Self.compaction(start: 14, covering: [9, 5, 6, 12, 13], floor: 15)
            + [Self.user(18), LedgerEntry(seq: 19, kind: .request(Self.request))] + Self.reply(20, request: 19, sent: [16, 18])
        return zip([a, b, c, d], ages).map { ($0, $1) }
    }

    @Test("两次压缩后 A、B、C 都删(引用一路往前也不传到链头);删前删后模型视图逐条相同;视图下界之后的回复照样复原")
    func prunesCoveredPrefix() async throws {
        let journal = tempLedgerJournal("segments")
        let ids = try await writeChain(journal, twoCompactions(ages: [40, 40, 40, 40]))
        let before = try #require(journal.readWholeLedger())
        journal.prune(keepingDays: 30)
        #expect(ids.map { exists(journal, $0) } == [false, false, false, true])
        let after = try #require(journal.readWholeLedger())
        #expect(after.compactedForModel() == before.compactedForModel())
        #expect(after.foldIssues.isEmpty)
        #expect(try after.restoredRequest(forReplySeq: 20) == before.restoredRequest(forReplySeq: 20))
    }

    @Test("只压过一次:保留尾部所在的 B 还在视图里,B 里的回复 #6 在视图下界之后、发出过 A 的条目,A 也留")
    func tailSegmentKeptUntilCovered() async throws {
        let journal = tempLedgerJournal("segments-tail")
        // 只有第一次压缩:B 里的 #5、#6 还在模型视图里
        let segments = Array(twoCompactions(ages: [40, 40, 40, 40]).prefix(3))
        let ids = try await writeChain(journal, segments)
        let before = try #require(journal.readWholeLedger())
        journal.prune(keepingDays: 30)
        #expect(ids.map { exists(journal, $0) } == [true, true, true])
        #expect(try #require(journal.readWholeLedger()).entries.first?.seq == 1)  // #6 发出过的 #1–#5 都还在
        let after = try #require(journal.readWholeLedger())
        #expect(after.compactedForModel() == before.compactedForModel())
        #expect(try after.restoredRequest(forReplySeq: 12) == before.restoredRequest(forReplySeq: 12))
    }

    @Test("30 天内写过的段不删,它之后的也不删(只删前缀)")
    func recentSegmentStopsPruning() async throws {
        let journal = tempLedgerJournal("segments-recent")
        let ids = try await writeChain(journal, twoCompactions(ages: [40, 10, 40, 40]))
        journal.prune(keepingDays: 30)
        #expect(ids.map { exists(journal, $0) } == [false, true, true, true])
    }

    @Test("最旧的段里还有在用的条目:一段也不删")
    func liveOldestStopsPruning() async throws {
        let journal = tempLedgerJournal("segments-live")
        let ids = try await writeChain(journal, [((1...2).map(Self.user), 40), ([Self.user(3)], 40)])
        journal.prune(keepingDays: 30)
        #expect(ids.map { exists(journal, $0) } == [true, true])
    }

    @Test("视图下界之前的回复不再保证:C 不满 30 天留下,A、B 照删;C 里的回复 #12 复原时如实报缺,#20 照样复原")
    func repliesBeforeViewFloorNotGuaranteed() async throws {
        let journal = tempLedgerJournal("segments-referenced")
        let ids = try await writeChain(journal, twoCompactions(ages: [40, 40, 10, 10]))
        let before = try #require(journal.readWholeLedger())
        journal.prune(keepingDays: 30)
        #expect(ids.map { exists(journal, $0) } == [false, false, true, true])
        let after = try #require(journal.readWholeLedger())
        #expect(after.compactedForModel() == before.compactedForModel())
        #expect(throws: RequestRestoreError.itemMissing(seq: 5)) { try after.restoredRequest(forReplySeq: 12) }
        #expect(try after.restoredRequest(forReplySeq: 20) == before.restoredRequest(forReplySeq: 20))
    }

    @Test("留下的 C 满 30 天之后跟着删,最新一段永远留")
    func keptSegmentPrunedOnceOld() async throws {
        let journal = tempLedgerJournal("segments-referrer")
        let ids = try await writeChain(journal, twoCompactions(ages: [40, 40, 10, 10]))
        journal.prune(keepingDays: 30)
        #expect(ids.map { exists(journal, $0) } == [false, false, true, true])
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-40 * 86_400)],
                                              ofItemAtPath: journal.fileURL(for: ids[2]).path)
        journal.prune(keepingDays: 30)
        #expect(ids.map { exists(journal, $0) } == [false, false, false, true])
        let after = try #require(journal.readWholeLedger())
        #expect(try after.restoredRequest(forReplySeq: 20).items.count == 2)
    }

    @Test("不在主链上的旧 Agent 记录与听写记录照旧按 30 天删;主链上留着的段,附件目录也留着")
    func offChainFilesUseOldRule() async throws {
        let journal = tempLedgerJournal("segments-off")
        let fm = FileManager.default
        let stray = await writeAgentSession(journal, id: "20191231-100000-ffffff", [.item(.init(item: .user("用户说:「旧」")))])
        let ids = try await writeChain(journal, [((1...2).map(Self.user), 40)])
        let attachments = journal.directory.appendingPathComponent(ids[0])
        try fm.createDirectory(at: attachments, withIntermediateDirectories: true)
        for url in [journal.fileURL(for: stray), attachments, journal.fileURL(for: ids[0])] {
            try fm.setAttributes([.modificationDate: Date().addingTimeInterval(-40 * 86_400)], ofItemAtPath: url.path)
        }
        journal.prune(keepingDays: 30)
        #expect(!exists(journal, stray))
        #expect(exists(journal, ids[0]))
        #expect(fm.fileExists(atPath: attachments.path))
    }

    @Test("目录里有更新的干活 Agent 记录(kind = task):读主链与清理都不受影响,它自己按 30 天留")
    @MainActor
    func newerTaskRecordIgnored() async throws {
        let journal = tempLedgerJournal("segments-task")
        let ids = try await writeChain(journal, twoCompactions(ages: [40, 10, 40, 40]))
        let before = try #require(journal.loadMainLedger()).segments.map(\.id)
        let runner = WorkerAgentRunner(profile: .desktop, model: ControlledModel([ControlledModel.call("click"), ControlledModel.say("好")]),
                                       tools: FakeWorkerTools(), sensors: BlankScreenSensor(), approvals: TaskCardApprover(), permissions: PermissionState(),
                                       frontmostBundleID: { nil }, landing: { $0 }, journal: journal)
        let result = await runner.run(WorkerTask(taskID: "t-1", kind: "desktop", instruction: "x", triggerSeq: 1, rootSeq: 1),
                                      inbox: AgentInbox()) { _ in }
        let taskID = try #require(result.journalID)
        #expect(taskID > ids[3])
        #expect(try #require(journal.loadMainLedger()).segments.map(\.id) == before)
        journal.prune(keepingDays: 30)
        #expect(ids.map { exists(journal, $0) } == [false, true, true, true])
        #expect(exists(journal, taskID))
    }

    @Test("重启只读要用的段:内存里的账从视图下界起,视图与读整本逐条相同;更早的段不解析")
    func restoreReadsOnlyNeededSegments() async throws {
        let journal = tempLedgerJournal("segments-needed")
        let ids = try await writeChain(journal, twoCompactions(ages: [1, 1, 1, 1]))
        let load = try #require(journal.loadMainLedger())
        #expect(load.segments.map(\.id) == [ids[3]])
        #expect(load.olderHead == ids[2])
        let restored = journal.restoreLedger(from: load)
        let whole = try #require(journal.readWholeLedger())
        #expect(restored.conversation.compactedForModel() == whole.compactedForModel())
        #expect(restored.conversation.entries.first?.seq == 15)
        #expect(restored.conversation.foldIssues.isEmpty)
        // 只有第一次压缩时,视图下界在 B(保留尾部 #5);B 里的回复 #6 在下界之后、发出过 A 的条目:从 A 读起
        let tail = tempLedgerJournal("segments-needed-tail")
        let tailIDs = try await writeChain(tail, Array(twoCompactions(ages: [1, 1, 1, 1]).prefix(3)))
        #expect(try #require(tail.loadMainLedger()).segments.map(\.id) == tailIDs)
        // 都在 30 天内:读了的段都留,更早没读的段也不删
        journal.prune(keepingDays: 30, mainLedger: load)
        #expect(ids.map { exists(journal, $0) } == [true, true, true, true])
    }
}
