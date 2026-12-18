import Foundation
import Testing
import AgentCore
@testable import Session

/// 用量与「被打断」标记随账上的条目落盘、读回(ADR-0026 第 3 节、4.3);任务结果带用量合计。
/// 这一批只透传:循环还不往账上放,这里是手动带上之后一路不丢
@MainActor
@Suite("用量透传", .timeLimit(.minutes(1)))
struct UsagePassThroughTests {
    private static let usage = TokenUsage(input: 9, output: 3, cachedInput: 4, total: 12)

    /// 条目的落盘样子(与公共字段平铺在同一个对象里,这里只编条目本身)
    private func line(_ record: ItemRecord) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys  // 键按字序:方便拿整串字符串对落盘的样子
        return String(decoding: try encoder.encode(record), as: UTF8.self)
    }

    @Test("会话记录条目:没用的字段落盘时不写,旧条目读回是空与 false;带了的原样往返,与账条目互转不丢")
    func itemRecordCodec() throws {
        let plain = ItemRecord(item: .assistant(AssistantMessage(text: "好")), ledgerSeq: 3)
        let plainText = try line(plain)
        #expect(!plainText.contains("usage") && !plainText.contains("interrupted"))
        let old = try JSONDecoder().decode(ItemRecord.self, from: Data(#"{"role":"assistant","text":"旧","ledgerSeq":7}"#.utf8))
        #expect(old.usage == nil && !old.interrupted)
        let marked = ItemRecord(item: .assistant(AssistantMessage(text: "说到一半")), ledgerSeq: 4, usage: Self.usage, interrupted: true)
        let decoded = try JSONDecoder().decode(ItemRecord.self, from: JSONEncoder().encode(marked))
        #expect(decoded == marked)
        #expect(marked.ledgerEntry?.usage == Self.usage)
        #expect(marked.ledgerEntry?.interrupted == true)
        // 反过来,账上的条目落成记录行时也带上(会话记录走的是这一向)
        let bridged = try #require(marked.ledgerEntry)
        guard case .item(let record) = JournalEntry.ledger(bridged) else {
            Issue.record("会话条目应当走 item 行")
            return
        }
        #expect(record == marked)
        #expect(try line(marked).contains(#""usage":{"cachedInput":4,"input":9,"output":3,"total":12}"#))
        #expect(try line(marked).contains(#""interrupted":true"#))
    }

    @Test("账上带了用量与「被打断」:会话记录照落,重启拼回的账上还在")
    func journalKeepsUsage() async throws {
        let journal = tempLedgerJournal("usage-pass-through")
        defer { try? FileManager.default.removeItem(at: journal.directory) }
        let tape = await journal.open(.init(kind: .agent, model: "glm"))
        let recorder = AgentRecorder(tape: tape, model: "glm", started: .now)
        await recorder.observe(Appended(entry: LedgerEntry(seq: 1, kind: .item(.user("第一句"), .append))))
        await recorder.observe(Appended(entry: LedgerEntry(seq: 2, kind: .item(.assistant(AssistantMessage(text: "说到")), .append),
                                                              requestStamp: RequestStamp(requestSeq: 1, sentSeqs: [1], runtimeContext: nil),
                                                              usage: Self.usage, interrupted: true)))
        await recorder.observe(CompactionAppended(entry: LedgerEntry(seq: 3, kind: .item(.user("检查点"), .replace(firstSeq: 1, lastSeq: 1, anchorSeq: 1)))))
        await recorder.end(.done)
        let text = try String(contentsOf: journal.fileURL(for: tape.id), encoding: .utf8)
        // 只有带的那一条写,别的条目行没有
        #expect(text.components(separatedBy: "\"usage\"").count == 2)
        #expect(text.components(separatedBy: "\"interrupted\"").count == 2)
        let restored = try #require(journal.restoreLedger())
        let reply = try #require(restored.conversation.entries.first { $0.seq == 2 })
        #expect(reply.usage == Self.usage && reply.interrupted)
        #expect(restored.conversation.entries.first { $0.seq == 3 }?.usage == nil)
    }

    @Test("结局的轻重:输出被截断比做完重、比到墙轻(一场里记最重的那一轮)")
    func truncatedSeverity() {
        #expect(MainAgentRunner.severity(.done) < MainAgentRunner.severity(.truncated))
        #expect(MainAgentRunner.severity(.truncated) < MainAgentRunner.severity(.stepLimit))
    }

    @Test("任务结果带用量:收尾行跟着带(完成、失败都一样);没带为空,旧收尾行读回不报错")
    func taskRunEndCarriesUsage() throws {
        let completed = WorkerTaskResult(outcome: .completed(conclusion: "好了"), journalID: "j", noticesRead: 1, noticesUnread: 0,
                                         usage: Self.usage)
        #expect(WorkerAgentRunner.runEnd(completed, unread: []).usage == Self.usage)
        let failed = WorkerTaskResult(outcome: .failed(.error, detail: "坏了"), journalID: "j", noticesRead: 0, noticesUnread: 0,
                                      usage: Self.usage)
        #expect(WorkerAgentRunner.runEnd(failed, unread: []).usage == Self.usage)
        let bare = WorkerTaskResult(outcome: .completed(conclusion: "好"), journalID: nil, noticesRead: 0, noticesUnread: 0)
        #expect(bare.usage == nil)
        #expect(WorkerAgentRunner.runEnd(bare, unread: []).usage == nil)
        let old = try JSONDecoder().decode(JournalEntry.TaskRunEnd.self,
                                           from: Data(#"{"result":"completed","conclusion":"旧","noticesRead":0,"unreadNotices":[]}"#.utf8))
        #expect(old.usage == nil)
    }
}
