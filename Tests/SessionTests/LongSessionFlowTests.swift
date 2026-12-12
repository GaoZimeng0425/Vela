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

    private static let goodDraft = CheckpointTemplate.sections.enumerated()
        .map { "## \($0.offset + 1). \($0.element)\n无" }.joined(separator: "\n")

    @Test("瘦身短版的 #N 跨重启有效:重启按账序号原样重建,短版仍盖着原文、指向的序号上就是原文")
    func shortVersionSeqSurvivesRestart() async throws {
        let journal = tempLedgerJournal("slim-restart")
        let big = String(repeating: "长", count: 9_000)
        let model = LedgerScriptedModel([AssistantMessage(text: "", calls: [ToolCall(id: "c1", name: "shell", args: [:])]),
                                         AssistantMessage(text: "看完了")])
        let slimming = ToolResultSlimming(budget: ContextBudget(windowTokens: 6_000))
        let flow = Self.makeFlow(model, journal: journal, tools: LedgerQuickTools(output: big), compactor: slimming)
        await flow.run(typed: "看日志")
        let restarted = Self.makeFlow(LedgerScriptedModel([AssistantMessage(text: "好")]), journal: journal)
        let log = try #require(restarted.lastLog)
        #expect(log == flow.lastLog)
        let short = try #require(log.compactedForModel().compactMap { item -> String? in
            if case .toolResult(_, _, let result) = item, result.detail.contains("完整内容见 #") { return result.detail }
            return nil
        }.first)
        let seq = try #require(Int(short.split(separator: "#").last!.prefix { $0.isNumber }))
        #expect(log.entries.first { $0.seq == seq }?.item == .toolResult(callID: "c1", name: "shell", result: .success(big)))
    }

    @Test("压缩换新文件段:新段开头是四条压缩记录与重记的请求配置;重启原样重建,接着再说一句照常")
    func compactionStartsNewSegment() async throws {
        let journal = tempLedgerJournal("rotate")
        let long = String(repeating: "话", count: 1_200)
        let model = LedgerScriptedModel([AssistantMessage(text: "好")])
        let compaction = SummaryCompaction(slimming: ToolResultSlimming(budget: ContextBudget(windowTokens: 8_000)),
                                           model: LedgerScriptedModel([AssistantMessage(text: Self.goodDraft)]), modelName: "cheap")
        let flow = Self.makeFlow(model, journal: journal, compactor: compaction)
        for n in 1...6 { await flow.run(typed: "第\(n)句" + long) }
        let ledger = try #require(flow.lastLog)
        #expect(ledger.entries.contains { if case .compactionEnd(let end) = $0.kind { return end.failure == nil } else { return false } })

        let segment = try #require(try newestFileContaining(journal) { if case .ledgerRecord(let e) = $0, case .compactionStart = e.kind { return true } else { return false } })
        let types = segment.map(\.type)
        let startIndex = try #require(types.firstIndex(of: "compaction-start"))
        #expect(Array(types.prefix(2)) == ["session-start", "continuation"])
        #expect(startIndex == 2)
        #expect(Array(types[startIndex..<(startIndex + 4)]) == ["compaction-start", "compaction-summary", "item", "compaction-end"], "\(types)")
        // 压缩之后的第一次请求重记请求配置,落在新段里、排在这一段的第一条回复之前(中间是这一步的新观察)
        let requestIndex = try #require(types.firstIndex(of: "request"))
        let firstReply = segment.firstIndex { if case .item(let r) = $0, case .assistant = r.item { return true } else { return false } }
        #expect(requestIndex < (firstReply ?? .max))

        let restarted = Self.makeFlow(LedgerScriptedModel([AssistantMessage(text: "接着")]), journal: journal)
        #expect(restarted.lastLog == flow.lastLog)
        await restarted.run(typed: "还在吗")
        #expect(restarted.lastLog?.foldIssues.isEmpty == true)
        #expect(restarted.lastLog?.items.count == ledger.items.count + 3)  // 用户话、观察、回复
    }

    /// 最新的那个含有某种行的记录文件(按文件名排序)。
    private func newestFileContaining(_ journal: SessionJournal, _ match: (JournalEntry) -> Bool) throws -> [JournalEntry]? {
        let names = try FileManager.default.contentsOfDirectory(atPath: journal.directory.path).filter { $0.hasSuffix(".jsonl") }.sorted()
        for name in names.reversed() {
            let entries = try SessionJournal.readLines(journal.directory.appendingPathComponent(name)).map(\.entry)
            if entries.contains(where: match) { return entries }
        }
        return nil
    }
}
