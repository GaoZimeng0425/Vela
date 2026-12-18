import Foundation
import Testing
import AgentCore
import SessionCore
@testable import Session

/// 用量与「被打断」标记随会话日志落盘、读回(ADR-0026 第 3 节、4.3;ADR-0033 第 11.3 节:用量记在 `assistant/message` 上)。
/// 这一批只透传:循环不编造这两样,这里手动带上之后一路不丢。
@MainActor
@Suite("用量透传", .timeLimit(.minutes(1)))
struct UsagePassThroughTests {
    // AgentCore 与 SessionCore 都有 `TokenUsage`、`AssistantMessage`:这里说的是 provider 层那两个(AgentCore 的)
    typealias AssistantMessage = AgentCore.AssistantMessage
    typealias TokenUsage = AgentCore.TokenUsage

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
        // 反过来,账上的条目落成记录行时也带上(旧格式转换器走的是这一向)
        let bridged = try #require(marked.ledgerEntry)
        guard case .item(let record) = JournalEntry.ledger(bridged) else {
            Issue.record("会话条目应当走 item 行")
            return
        }
        #expect(record == marked)
        #expect(try line(marked).contains(#""usage":{"cachedInput":4,"input":9,"output":3,"total":12}"#))
        #expect(try line(marked).contains(#""interrupted":true"#))
    }

    @Test("回复带了用量与「被打断」:会话日志照落,落盘后冷读回来还在;别的回复没有")
    func journalKeepsUsage() async throws {
        let (sessions, root) = try tempSessions("usage-pass-through")
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try sessions.create(kind: AgentSessions.dialogueKind, model: "glm")
        try session.append(.userMessage(UserMessage(id: "event:1", content: [.text(TextBlock(text: "第一句"))], source: .user)),
                           surfaceOp: .append)
        try session.append(.assistantMessage(AssistantMessageData(
            turn: 1, step: 1,
            message: SessionCore.AssistantMessage(id: "a1", content: [.text(TextBlock(text: "说到"))],
                                                  source: ModelMessageSource(provider: "vela", model: "glm")),
            stream: [], usage: SessionRequestAssembly.usage(Self.usage), interrupted: true)),
            surfaceOp: .append)
        try session.append(.userMessage(UserMessage(id: "event:2", content: [.text(TextBlock(text: "第二句"))], source: .user)),
                           surfaceOp: .append)
        await sessions.retire(session)  // 模拟进程退出:从盘上冷读

        let events = try await sessions.events(of: session.id)
        let replies = events.compactMap { event -> AssistantMessageData? in
            guard case .assistantMessage(let data) = event.data else { return nil }
            return data
        }
        #expect(replies.count == 1)
        #expect(SessionRequestAssembly.usage(try #require(replies.first?.usage)) == Self.usage)
        #expect(replies.first?.interrupted == true)
    }

    @Test("任务结果带用量:收尾记录跟着带(完成、失败都一样);没带为空,旧收尾记录读回不报错")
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
