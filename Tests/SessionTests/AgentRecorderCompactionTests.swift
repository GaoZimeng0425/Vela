import Foundation
import Testing
import AgentCore
@testable import Session

/// 会话记录与压缩口(ADR-0024 4.8 第 2 条:会话记录用原样投影):瘦身短版不当普通条目落盘,
/// 重启回读时同一个调用只有一条结果。
@MainActor
@Suite("AgentRecorder·压缩口")
struct AgentRecorderCompactionTests {
    @Test("compactionAppended 不写进会话记录;重启回读同 callID 只一条结果,且是原文")
    func replacementNotJournaled() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("vela-recorder-\(UUID().uuidString)")
        let journal = SessionJournal(directory: dir)
        let tape = await journal.open(.init(kind: .agent, model: "glm"))
        let recorder = AgentRecorder(tape: tape, model: "glm", started: .now)
        let call = ToolCall(id: "c1", name: "shell", args: [:])
        let full = ConversationItem.toolResult(callID: "c1", name: "shell", result: .success(String(repeating: "长", count: 9_000)))
        let short = ConversationItem.toolResult(callID: "c1", name: "shell", result: .success("长…完整内容见 #3"))
        await recorder.observe(.appended(.user("用户说:「看日志」")))
        await recorder.observe(.appended(.assistant(AssistantMessage(text: "", calls: [call]))))
        await recorder.observe(.appended(full))
        await recorder.observe(.compactionAppended(
            LedgerEntry(seq: 4, kind: .item(short, .replace(firstSeq: 3, lastSeq: 3, anchorSeq: 3)))))
        await recorder.observe(.appended(.assistant(AssistantMessage(text: "看完了"))))
        await recorder.end(.done)

        let lines = try SessionJournal.readLines(journal.fileURL(for: tape.id))
        #expect(lines.filter { if case .item = $0.entry { return true }; return false }.count == 4)
        let seed = try #require(journal.lastAgentChain(budget: 60))
        let results = seed.conversation.items.filter { if case .toolResult("c1", _, _) = $0 { return true }; return false }
        #expect(results == [full])
    }
}
