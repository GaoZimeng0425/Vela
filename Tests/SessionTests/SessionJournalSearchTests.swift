import Foundation
import Testing
import AgentCore
@testable import Session

/// 翻记录查账(ADR-0024 4.9 第 3 条):逐段扫当前这本与「重新开始」归档的旧账,按时间范围,跳过指定工具的结果,可中途停
@Suite("会话记录·查账", .timeLimit(.minutes(1)))
struct SessionJournalSearchTests {
    private static func user(_ text: String) -> ConversationItem { .user("用户说:「\(text)」") }

    /// 旧账一段(10 天前)+「重新开始」的新账一段(1 天前)
    private func twoBooks(_ now: Date) async -> SessionJournal {
        let journal = tempLedgerJournal("search")
        let old = SessionTape(id: "20261204-100000-aaaaaa", journal: journal, now: { now.addingTimeInterval(-10 * 86_400) })
        await old.record(.sessionStart(.init(kind: .agent)))
        await old.record(.ledger(LedgerEntry(seq: 1, kind: .item(Self.user("清理旧的"), .append))))
        await old.record(.ledger(LedgerEntry(seq: 2, kind: .item(.assistant(AssistantMessage(text: "好")), .append))))
        let new = SessionTape(id: "20261213-100000-bbbbbb", journal: journal, now: { now.addingTimeInterval(-86_400) })
        await new.record(.sessionStart(.init(kind: .agent)))
        await new.record(.ledgerRestart(.init(archived: "20261204-100000-aaaaaa")))
        await new.record(.ledger(LedgerEntry(seq: 1, kind: .item(Self.user("清理新的"), .append))))
        await new.record(.ledger(LedgerEntry(seq: 2, kind: .item(.toolResult(callID: "c1", name: "search_history",
                                                                             result: .success("清理 的上次结果")), .append))))
        await new.record(.ledger(LedgerEntry(seq: 3, kind: .item(.observation(Observation(text: "清理")), .append))))
        await new.record(.ledger(LedgerEntry(seq: 4, kind: .item(.toolResult(callID: "c2", name: "shell",
                                                                             result: .success("清理完成")), .append))))
        return journal
    }

    @Test("当前这本与「重新开始」归档的旧账都扫,旧账标书号;观察与跳过的工具结果不算;按时间从旧到新")
    func searchesArchivedBooks() async {
        let now = Date()
        let journal = await twoBooks(now)
        let result = journal.searchLedgers("清理", in: DateInterval(start: now.addingTimeInterval(-30 * 86_400), end: now),
                                           skippingTools: ["search_history"])
        let hits = result.hits
        #expect(result.newestSeq == 4 && !result.incomplete)
        #expect(hits.map(\.book) == [1, 0, 0])
        #expect(hits.map(\.seq) == [1, 1, 4])
        #expect(hits.map(\.text) == [Self.user("清理旧的").text, Self.user("清理新的").text, "shell:清理完成"])
        // 落盘时刻精确到毫秒
        #expect(abs((hits.first?.at ?? .distantPast).timeIntervalSince(now.addingTimeInterval(-10 * 86_400))) < 0.01)
    }

    @Test("时间范围外的不算:只看最近 2 天就不进旧账")
    func respectsRange() async {
        let now = Date()
        let journal = await twoBooks(now)
        let hits = journal.searchLedgers("清理", in: DateInterval(start: now.addingTimeInterval(-2 * 86_400), end: now)).hits
        #expect(hits.allSatisfy { $0.book == 0 })
        #expect(hits.map(\.seq) == [1, 2, 4])
        let early = journal.searchLedgers("清理", in: DateInterval(start: now.addingTimeInterval(-11 * 86_400),
                                                                 end: now.addingTimeInterval(-9 * 86_400))).hits
        #expect(early.map(\.book) == [1])
    }

    @Test("停止了就不再往下读")
    func stopsWhenCancelled() async {
        let now = Date()
        let journal = await twoBooks(now)
        let range = DateInterval(start: now.addingTimeInterval(-30 * 86_400), end: now)
        #expect(journal.searchLedgers("清理", in: range, isCancelled: { true }).hits.isEmpty)
        // 读完第一段才停:只有当前这本
        var reads = 0
        let partial = journal.searchLedgers("清理", in: range, isCancelled: { reads += 1; return reads > 1 }).hits
        #expect(!partial.isEmpty && partial.allSatisfy { $0.book == 0 })
    }
}

extension SessionJournalSearchTests {
    @Test("链上更早的一段在盘上却读不出(空文件、坏内容):交回已找到的,标明不全")
    func missingSegmentMarksIncomplete() async throws {
        let now = Date()
        let range = DateInterval(start: now.addingTimeInterval(-30 * 86_400), end: now)
        for broken in [Data(), Data("坏了,不是 JSON\n".utf8)] {  // 空文件、坏内容
            let journal = await twoBooks(now)
            try broken.write(to: journal.fileURL(for: "20261204-100000-aaaaaa"))
            let result = journal.searchLedgers("清理", in: range)
            #expect(result.incomplete)
            #expect(result.hits.allSatisfy { $0.book == 0 } && !result.hits.isEmpty)
        }
    }

    @Test("链上那段不在,但盘上还有更早、落在查询范围里的主 Agent 账段:不是保留期清的,链断在中间,标不全")
    func missingWithOlderSegmentIsIncomplete() async throws {
        let now = Date()
        let journal = await twoBooks(now)
        let older = SessionTape(id: "20261203-100000-cccccc", journal: journal, now: { now.addingTimeInterval(-11 * 86_400) })
        await older.record(.sessionStart(.init(kind: .agent)))
        await older.record(.ledger(LedgerEntry(seq: 1, kind: .item(Self.user("更早的"), .append))))
        try FileManager.default.removeItem(at: journal.fileURL(for: "20261204-100000-aaaaaa"))
        let range = DateInterval(start: now.addingTimeInterval(-30 * 86_400), end: now)
        #expect(journal.searchLedgers("清理", in: range).incomplete)
        // 更早那段整段早于查询范围:清掉中间那段不影响这次查,不算不全
        #expect(!journal.searchLedgers("清理", in: DateInterval(start: now.addingTimeInterval(-10.5 * 86_400), end: now)).incomplete)
    }

    @Test("断链往前找:隔着超过上限份的干活 Agent 记录才有更早的主 Agent 账段,看满上限按可能不全报;中途被停止不报、不再往下看")
    func olderSegmentProbeLimitAndCancel() async throws {
        let now = Date()
        let journal = await twoBooks(now)
        let older = SessionTape(id: "20261203-100000-cccccc", journal: journal, now: { now.addingTimeInterval(-11 * 86_400) })
        await older.record(.sessionStart(.init(kind: .agent)))
        await older.record(.ledger(LedgerEntry(seq: 1, kind: .item(Self.user("更早的"), .append))))
        // 文件名排在缺的那段与更早那段之间:干活 Agent 的记录,比上限多一份
        for index in 0...SessionJournal.olderSegmentProbeLimit {
            let run = SessionTape(id: String(format: "20261203-%06d-dddddd", 110_000 + index), journal: journal, now: { now })
            await run.record(.sessionStart(.init(kind: .task)))
        }
        try FileManager.default.removeItem(at: journal.fileURL(for: "20261204-100000-aaaaaa"))
        let range = DateInterval(start: now.addingTimeInterval(-30 * 86_400), end: now)
        #expect(journal.searchLedgers("清理", in: range).incomplete)
        // 更早那段(11 天前结束)早于查询范围起点:要是找到了它,答案是「不算不全」;
        // 只有看满上限没找到、按可能不全报,才标不全
        #expect(journal.searchLedgers("清理", in: DateInterval(start: now.addingTimeInterval(-10.5 * 86_400), end: now)).incomplete)

        // 读完当前这本、往前找时被停止:不报不全,停止后不再查
        var asks = 0
        let stopped = journal.searchLedgers("清理", in: range, isCancelled: {
            asks += 1
            return asks > 2  // 头两次(读当前这本、读到缺的那段)放行,往前找的第一份就停
        })
        #expect(!stopped.incomplete)
        #expect(asks == 3)
    }

    @Test("链上那段已按保留期清掉(文件不在):链到头,不算不全")
    func prunedSegmentIsChainHead() async throws {
        let now = Date()
        let journal = await twoBooks(now)
        try FileManager.default.removeItem(at: journal.fileURL(for: "20261204-100000-aaaaaa"))
        let result = journal.searchLedgers("清理", in: DateInterval(start: now.addingTimeInterval(-30 * 86_400), end: now))
        #expect(!result.incomplete)
        #expect(result.hits.allSatisfy { $0.book == 0 } && !result.hits.isEmpty)
    }
}

private extension ConversationItem {
    var text: String {
        if case .user(let said) = self { said } else { "" }
    }
}
