import Foundation
import Testing
import AgentCore
@testable import Session

/// 转换器还在用的旧格式读法(`Sources/Session/Upgrade/Legacy/`):分本、整本读、找最新一段。
/// 旧格式自己不再有运行时;这里钉住这几处读法在搬家、精简之后不变形(拼账 `rebuild` 的读法由转换器的测试盖)
@Suite("旧格式读法", .timeLimit(.minutes(1)))
struct LegacyJournalReaderTests {
    private func id(_ day: Int, _ suffix: String = "aaaaaa") -> String {
        String(format: "202612%02d-100000-%@", day, suffix)
    }

    private func makeRoot() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("vela-legacy-reader-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func user(_ seq: Int) -> JournalEntry {
        .item(ItemRecord(item: .user("用户说:「\(seq)」"), ledgerSeq: seq))
    }

    /// 写一场旧格式的记录:逐行编码,一行一个 JSON
    private func write(_ root: URL, _ id: String, _ entries: [JournalEntry]) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        var data = Data()
        for (seq, entry) in entries.enumerated() {
            data += try encoder.encode(JournalLine(sessionId: id, seq: seq, timestamp: Date(timeIntervalSince1970: 1_766_000_000 + Double(seq)),
                                                   entry: entry, timing: nil))
            data.append(0x0A)
        }
        try data.write(to: root.appendingPathComponent("\(id).jsonl"))
    }

    @Test("整本读:从最新一段沿接续行读到链头,从旧到新;「重新开始」的新账第一段不接归档的那本")
    func loadLedgerFollowsContinuation() throws {
        let root = try makeRoot()
        try write(root, id(1), [.sessionStart(.init(kind: .agent)), user(1), user(2)])
        try write(root, id(2), [.sessionStart(.init(kind: .agent)), .continuation(.init(from: id(1), ledgerItems: 2)), user(3)])
        try write(root, id(3), [.sessionStart(.init(kind: .agent)), .ledgerRestart(.init(archived: id(2))), user(1)])
        let journal = SessionJournal(directory: root)
        let book = try #require(journal.loadLedger(head: id(2)))
        #expect(book.map(\.id) == [id(1), id(2)])
        #expect(book.flatMap(\.ledger).map(\.seq) == [1, 2, 3])
        #expect(journal.loadLedger(head: id(3))?.map(\.id) == [id(3)])
    }

    @Test("读不了的不读:外来的 id 不碰盘;文件不在、读不出、不是主 Agent 的记录都是 nil")
    func loadLedgerRejects() throws {
        let root = try makeRoot()
        try write(root, id(1), [.sessionStart(.init(kind: .agent)), user(1)])
        try write(root, id(2), [.sessionStart(.init(kind: .task))])
        try Data("坏了,不是 JSON\n".utf8).write(to: root.appendingPathComponent("\(id(3)).jsonl"))
        let journal = SessionJournal(directory: root)
        #expect(journal.loadLedger(head: "../../x") == nil)
        #expect(journal.loadLedger(head: id(4)) == nil)
        #expect(journal.loadLedger(head: id(2)) == nil)
        #expect(journal.loadLedger(head: id(3)) == nil)
    }

    @Test("接续行成环的坏链:每段只读一次")
    func cycleReadOnce() throws {
        let root = try makeRoot()
        try write(root, id(1), [.sessionStart(.init(kind: .agent)), .continuation(.init(from: id(2), ledgerItems: 1)), user(1)])
        try write(root, id(2), [.sessionStart(.init(kind: .agent)), .continuation(.init(from: id(1), ledgerItems: 1)), user(2)])
        #expect(SessionJournal(directory: root).loadLedger(head: id(2))?.map(\.id) == [id(1), id(2)])
    }

    @Test("最新一段:取账序号最大的(同一秒里开的几场一起看);被接上或归档的更旧,先排除;只有旁注的、干活 Agent 的、新格式的都不算")
    func newestAgentSegment() throws {
        let root = try makeRoot()
        try write(root, id(1), [.sessionStart(.init(kind: .agent)), user(1)])
        try write(root, id(2), [.sessionStart(.init(kind: .agent)), .continuation(.init(from: id(1), ledgerItems: 1)), user(2)])
        // 「重新开始」写的新账第一段:账上还没有条目,也是候选
        try write(root, id(3, "000001"), [.sessionStart(.init(kind: .agent)), .ledgerRestart(.init(archived: id(2)))])
        // 同一秒里另有:只有旁注的
        try write(root, id(3, "000002"), [.sessionStart(.init(kind: .agent)),
                                          .inboxNote(.init(id: "event:7", slot: .steer, text: "x"))])
        // 更新的一秒:干活 Agent 的记录,与一份新格式(首行是会话头)的文件
        try write(root, id(4, "000001"), [.sessionStart(.init(kind: .task))])
        try Data(#"{"type":"session","id":"20261205-100000-000001","version":1,"createdAt":0}"# .utf8)
            .write(to: root.appendingPathComponent("\(id(5, "000001")).jsonl"))
        #expect(SessionJournal(directory: root).newestAgentSegment()?.id == id(3, "000001"))
    }

    @Test("分本:第一本是当前这本,其余是归档的(重新开始、切回指认的),切回过的旧前缀不单列;每本的段从新到旧")
    func ledgerBooks() throws {
        let root = try makeRoot()
        // A(两段)→ 重新开始 → B → 切回 A,接着 A 的头往下记
        try write(root, id(1), [.sessionStart(.init(kind: .agent)), user(1)])
        try write(root, id(2), [.sessionStart(.init(kind: .agent)), .continuation(.init(from: id(1), ledgerItems: 1)), user(2)])
        try write(root, id(3), [.sessionStart(.init(kind: .agent)), .ledgerRestart(.init(archived: id(2))), user(1)])
        try write(root, id(4), [.sessionStart(.init(kind: .agent)), .ledgerResume(.init(resumed: id(2), archived: id(3))), user(3)])
        let books = SessionJournal(directory: root).ledgerBooks()
        #expect(books.map(\.head) == [id(4), id(3)])
        #expect(books.map(\.segmentIDs) == [[id(4), id(2), id(1)], [id(3)]])
        // 盘上一场主 Agent 的记录都没有:没有本
        #expect(SessionJournal(directory: try makeRoot()).ledgerBooks().isEmpty)
    }
}
