import Foundation
import Testing
import AgentCore
@testable import Session

/// 长期会话落在现有的单 agent 上(ADR-0024 第 6 节第 3 步):账按序号接着记、重启原样重建。
@MainActor
@Suite("长期会话")
struct LongSessionFlowTests {
    private static func makeFlow(_ model: LedgerScriptedModel, journal: SessionJournal, tools: LedgerQuickTools = LedgerQuickTools(),
                                 compactor: any Compacting = NoCompaction(), now: @escaping @Sendable () -> TimeInterval = { Date().timeIntervalSince1970 }) -> AgentFlow {
        AgentFlow(transcriber: LedgerSilentTranscriber(), model: model, tools: tools, sensors: LedgerQuietSensor(),
                  status: LedgerSilentPanel(), now: now, journal: journal, modelName: "glm", feed: ChatFeed(), compactor: compactor)
    }

    @Test("重启时补的「已取消」结果随下一次运行补记进会话记录;再重启只有这一条,不重复补")
    func fillerJournaledOnNextRun() async throws {
        let journal = tempLedgerJournal("filler")
        let call = ToolCall(id: "c1", name: "shell", args: [:])
        _ = await writeAgentSession(journal, id: "20200101-100000-aaaaaa", [
            .ledger(LedgerEntry(seq: 1, kind: .item(.user("用户说:「跑一下」"), .append))),
            .ledger(LedgerEntry(seq: 2, kind: .item(.assistant(AssistantMessage(text: "", calls: [call])), .append))),
        ])
        let flow = Self.makeFlow(LedgerScriptedModel([AssistantMessage(text: "好")]), journal: journal)
        await flow.run(typed: "接着说")
        let restarted = Self.makeFlow(LedgerScriptedModel([AssistantMessage(text: "好")]), journal: journal)
        let log = try #require(restarted.lastLog)
        #expect(log == flow.lastLog)
        let fillers = log.items.filter { if case .toolResult("c1", _, _) = $0 { return true } else { return false } }
        #expect(fillers.count == 1)
        #expect(log.entries.map(\.seq) == Array(1...log.entries.count))
    }
}
