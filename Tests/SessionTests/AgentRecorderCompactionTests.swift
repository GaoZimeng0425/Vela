import Foundation
import Testing
import AgentCore
@testable import Session

/// 会话记录与压缩口(ADR-0024 4.8):替换条目带着账序号与标记落盘,重启按账序号原样重建——
/// 原样投影里是原文,模型视图里是短版,短版里的「#序号」跨重启有效。
@MainActor
@Suite("AgentRecorder·压缩口", .timeLimit(.minutes(1)))
struct AgentRecorderCompactionTests {
    @Test("替换条目带标记落 item 行;重启回读:原样投影同 callID 只一条且是原文,模型视图是短版")
    func replacementJournaledWithMark() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("vela-recorder-\(UUID().uuidString)")
        let journal = SessionJournal(directory: dir)
        let tape = await journal.open(.init(kind: .agent, model: "glm"))
        let recorder = AgentRecorder(tape: tape, model: "glm", started: .now)
        let call = ToolCall(id: "c1", name: "shell", args: [:])
        let full = ConversationItem.toolResult(callID: "c1", name: "shell", result: .success(String(repeating: "长", count: 9_000)))
        let short = ConversationItem.toolResult(callID: "c1", name: "shell", result: .success("长…完整内容见 #3"))
        await recorder.observe(appendedEvent(.user("用户说:「看日志」"), seq: 1))
        await recorder.observe(appendedEvent(.assistant(AssistantMessage(text: "", calls: [call])), seq: 2))
        await recorder.observe(appendedEvent(full, seq: 3))
        await recorder.observe(CompactionAppended(
            entry: LedgerEntry(seq: 4, kind: .item(short, .replace(firstSeq: 3, lastSeq: 3, anchorSeq: 3)))))
        await recorder.observe(appendedEvent(.assistant(AssistantMessage(text: "看完了")), seq: 5))
        await recorder.end(.done)

        let lines = try SessionJournal.readLines(journal.fileURL(for: tape.id))
        #expect(lines.filter { if case .item = $0.entry { return true }; return false }.count == 5)
        let seed = try #require(journal.restoreLedger())
        let results = seed.conversation.items.filter { if case .toolResult("c1", _, _) = $0 { return true }; return false }
        #expect(results == [full])
        #expect(seed.conversation.compactedForModel().contains(short))
        #expect(seed.conversation.entries.map(\.seq) == [1, 2, 3, 4, 5])
    }
}
