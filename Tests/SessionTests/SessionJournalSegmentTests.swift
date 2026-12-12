import Foundation
import Testing
import AgentCore
@testable import Session

/// 主 Agent 记录的分段清理(ADR-0024 4.8 第 8 条):30 天没写过、段里没有仍在模型视图里的条目、不是最新一段,
/// 三条都满足才删,且只从最旧的段删起;删段前后折叠出的模型视图逐条相同,清理边界之后的历史请求照样能复原。
@Suite("会话记录·分段清理")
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

    /// 两次压缩的一条链:A(#1–#4,被检查点一盖住)、B(#5–#6 保留尾部,后被检查点二盖住)、
    /// C(检查点一 + 回复 #12 发出 [9,5,6] + #14)、D(检查点二 + 重记的请求配置 + 回复 #21)。
    private func twoCompactions(ages: [Double]) -> [(entries: [LedgerEntry], ageDays: Double)] {
        let a = (1...4).map(Self.user)
        let b = [Self.user(5), Self.user(6)]
        let c = Self.compaction(start: 7, covering: [1, 2, 3, 4], floor: 5)
            + [LedgerEntry(seq: 11, kind: .request(Self.request))] + Self.reply(12, request: 11, sent: [9, 5, 6])
            + [Self.user(13)]
        let d = Self.compaction(start: 14, covering: [9, 5, 6, 12, 13], floor: 15)
            + [LedgerEntry(seq: 18, kind: .request(Self.request)), Self.user(19)] + Self.reply(20, request: 18, sent: [16, 19])
        return zip([a, b, c, d], ages).map { ($0, $1) }
    }

    @Test("旧段从最旧删起:段里已没有在用条目的都删;删前删后模型视图逐条相同;边界之后的请求照样复原")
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

    @Test("保留尾部所在的段要等下一次压缩把尾部盖住才可删;最新一段永远留")
    func tailSegmentKeptUntilCovered() async throws {
        let journal = tempLedgerJournal("segments-tail")
        // 只有第一次压缩:B 里的 #5、#6 还在模型视图里
        let segments = Array(twoCompactions(ages: [40, 40, 40, 40]).prefix(3))
        let ids = try await writeChain(journal, segments)
        let before = try #require(journal.readWholeLedger())
        journal.prune(keepingDays: 30)
        #expect(ids.map { exists(journal, $0) } == [false, true, true])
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

    @Test("被保留段的回复引用着的尾部段不删:A 删、B 留(C 里的回复当时发出过 B 的条目),边界后的回复都能复原")
    func referencedTailSegmentKept() async throws {
        let journal = tempLedgerJournal("segments-referenced")
        // C 还在 30 天内:A、B 本来都可删;C 里的回复 #12 当时发出过 B 的 #5、#6,所以 B 留下
        let ids = try await writeChain(journal, twoCompactions(ages: [40, 40, 10, 10]))
        let before = try #require(journal.readWholeLedger())
        journal.prune(keepingDays: 30)
        #expect(ids.map { exists(journal, $0) } == [false, true, true, true])
        let after = try #require(journal.readWholeLedger())
        #expect(after.compactedForModel() == before.compactedForModel())
        #expect(try after.restoredRequest(forReplySeq: 12) == before.restoredRequest(forReplySeq: 12))
        #expect(try after.restoredRequest(forReplySeq: 20) == before.restoredRequest(forReplySeq: 20))
    }

    @Test("引用它的段也满 30 天(再一次压缩已把那段的条目盖住):尾部段跟着一起删")
    func referencedTailPrunedWithReferrer() async throws {
        let journal = tempLedgerJournal("segments-referrer")
        let ids = try await writeChain(journal, twoCompactions(ages: [40, 40, 10, 10]))
        journal.prune(keepingDays: 30)
        #expect(ids.map { exists(journal, $0) } == [false, true, true, true])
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
        // 只有第一次压缩时,下界在 B(保留尾部),并上 C 里回复引用的 #5:从 B 读起
        let tail = tempLedgerJournal("segments-needed-tail")
        let tailIDs = try await writeChain(tail, Array(twoCompactions(ages: [1, 1, 1, 1]).prefix(3)))
        #expect(try #require(tail.loadMainLedger()).segments.map(\.id) == Array(tailIDs[1...]))
        // 都在 30 天内:读了的段都留,更早没读的段也不删
        journal.prune(keepingDays: 30, mainLedger: load)
        #expect(ids.map { exists(journal, $0) } == [true, true, true, true])
    }
}
