import Foundation
import Testing
import AgentCore
@testable import Session

/// 主 Agent 给记忆留的两个口(ADR-0024 4.9 第 2、10 条):检查点入账报给组装根、请求尾部带记忆目录。
@MainActor
@Suite("主 Agent·记忆的口", .timeLimit(.minutes(1)))
struct MainAgentMemoryHooksTests {
    /// 按调用次数依次给出的现画结果(用完重复最后一个)
    final class ScriptedCatalog: RuntimeContextProviding, @unchecked Sendable {
        private let lock = NSLock()
        private var renders: [String]
        init(_ renders: [String]) { self.renders = renders }
        func render() async -> String {
            lock.withLock { renders.count > 1 ? renders.removeFirst() : renders[0] }
        }
    }

    private static let goodDraft = CheckpointTemplate.sections.enumerated()
        .map { "## \($0.offset + 1). \($0.element)\n无" }.joined(separator: "\n")

    @Test("检查点入账即报一条:账序号与原文对得上,段 id 是检查点那一行实际落进的段(压缩换出来的新段)")
    func checkpointReportedWithItsSegment() async throws {
        let journal = tempLedgerJournal("checkpoint-hook")
        let long = String(repeating: "话", count: 1_200)
        let compaction = SummaryCompaction(slimming: ToolResultSlimming(budget: ContextBudget(windowTokens: 8_000)),
                                           model: LedgerScriptedModel([AssistantMessage(text: Self.goodDraft)]), modelName: "cheap")
        let flow = makeMainRunner(LedgerScriptedModel([AssistantMessage(text: "好")]), journal: journal, compactor: compaction)
        var records: [CheckpointRecord] = []
        flow.onCheckpointRecorded = { records.append($0) }
        for n in 1...6 { await flow.run(typed: "第\(n)句" + long) }
        // 会话记录里的检查点行(按账序号排):出处 = 它所在的段 + 账序号
        struct Line: Equatable { let journalID: String?; let seq: Int; let text: String }
        var journaled: [Line] = []
        let names = try FileManager.default.contentsOfDirectory(atPath: journal.directory.path).filter { $0.hasSuffix(".jsonl") }.sorted()
        for name in names {
            let lines = try SessionJournal.readLines(journal.directory.appendingPathComponent(name)).map(\.entry)
            for case .item(let record) in lines {
                guard case .replace(_, _, _, let summary)? = record.mark, summary != nil, case .user(let text) = record.item,
                      let seq = record.ledgerSeq else { continue }
                journaled.append(Line(journalID: String(name.dropLast(".jsonl".count)), seq: seq, text: text))
            }
            // 有检查点的段都以压缩记录开头(压缩换出来的新段,不是压缩前的旧段)
            if lines.contains(where: { if case .item(let r) = $0, case .replace(_, _, _, let s)? = r.mark { s != nil } else { false } }) {
                #expect(lines.dropFirst(2).first.map { if case .ledgerRecord(let e) = $0, case .compactionStart = e.kind { true } else { false } } == true)
            }
        }
        #expect(journaled.count >= 2)
        #expect(records.map { Line(journalID: $0.journalID, seq: $0.ledgerSeq, text: $0.text) } == journaled.sorted { $0.seq < $1.seq })
        // 账上留着的最近一个检查点就是最后报的那条
        let ledger = try #require(flow.lastLog)
        let latest = ledger.entries.last { if case .item(.user, .replace(_, _, _, let s)) = $0.kind { s != nil } else { false } }
        #expect(latest?.seq == records.last?.ledgerSeq)
    }

    @Test("瘦身短版不算检查点:不报")
    func slimmingNotReported() async throws {
        let journal = tempLedgerJournal("slim-hook")
        let big = String(repeating: "长", count: 9_000)
        let model = LedgerScriptedModel([AssistantMessage(text: "", calls: [ToolCall(id: "c1", name: "shell", args: [:])]),
                                         AssistantMessage(text: "看完了")])
        let flow = makeMainRunner(model, journal: journal, tools: LedgerQuickTools(output: big),
                                  compactor: ToolResultSlimming(budget: ContextBudget(windowTokens: 6_000)))
        var reported = 0
        flow.onCheckpointRecorded = { _ in reported += 1 }
        await flow.run(typed: "看日志")
        let ledger = try #require(flow.lastLog)
        #expect(ledger.entries.contains { if case .item(_, .replace) = $0.kind { true } else { false } })
        #expect(reported == 0)
    }

    @Test("每次请求尾部带记忆目录;重启后按账复原的历史请求(含目录)与当时发出的逐字相同")
    func catalogRestoredAfterRestart() async throws {
        let journal = tempLedgerJournal("catalog-restore")
        let model = LedgerScriptedModel([AssistantMessage(text: "好")])
        let catalog = ScriptedCatalog(["<vela:memory>\nt-1 2026-12-12 任务:扫下载\n</vela:memory>",
                                       "<vela:memory>\nn-00000a 2026-12-13 笔记:周五交周报\nt-1 2026-12-12 任务:扫下载\n</vela:memory>"])
        let flow = MainAgentRunner(model: model, tools: LedgerQuickTools(), status: LedgerSilentPanel(), journal: journal,
                                   modelName: "glm", feed: ChatFeed(), memoryCatalog: catalog)
        await flow.run(typed: "你好")
        await flow.run(typed: "上次那个呢")
        let sent = model.requests
        #expect(sent.count == 2)
        #expect(sent.allSatisfy { $0.runtimeContext?.hasPrefix("<vela:memory>") == true })
        #expect(sent[0].runtimeContext != sent[1].runtimeContext)

        let restarted = makeMainRunner(LedgerScriptedModel([AssistantMessage(text: "好")]), journal: journal)
        let log = try #require(restarted.lastLog)
        let replies = log.entries.filter { $0.requestStamp != nil }
        #expect(try replies.map { try log.restoredRequest(forReplySeq: $0.seq) } == sent)
    }

    /// 每次现画给出新的一版(带次数)
    final class ChangingCatalog: RuntimeContextProviding, @unchecked Sendable {
        private let lock = NSLock()
        private var n = 0
        func render() async -> String {
            let i = lock.withLock { () -> Int in
                n += 1
                return n
            }
            return "<vela:memory>\nn-00000\(i % 10) 2026-12-13 笔记:第 \(i) 版\n</vela:memory>"
        }
    }

    @Test("压缩换段并重启后:压缩之后的回复按账复原(含目录)与当时发出的逐字相同")
    func catalogRestoredAcrossCompactionAndRestart() async throws {
        let journal = tempLedgerJournal("catalog-compaction")
        let long = String(repeating: "话", count: 1_200)
        let model = LedgerScriptedModel([AssistantMessage(text: "好")])
        let compaction = SummaryCompaction(slimming: ToolResultSlimming(budget: ContextBudget(windowTokens: 8_000)),
                                           model: LedgerScriptedModel([AssistantMessage(text: Self.goodDraft)]), modelName: "cheap")
        let flow = MainAgentRunner(model: model, tools: LedgerQuickTools(), status: LedgerSilentPanel(), journal: journal,
                                   modelName: "glm", feed: ChatFeed(), memoryCatalog: ChangingCatalog(), compactor: compaction)
        for n in 1...7 { await flow.run(typed: "第\(n)句" + long) }
        let sent = model.requests
        #expect(sent.allSatisfy { $0.runtimeContext?.contains("<vela:memory>") == true })

        let restarted = makeMainRunner(LedgerScriptedModel([AssistantMessage(text: "好")]), journal: journal)
        let log = try #require(restarted.lastLog)
        let compactedAt = try #require(log.entries.last {
            if case .compactionEnd(let end) = $0.kind { end.failure == nil } else { false }
        }?.seq)
        let replies = log.entries.filter { $0.seq > compactedAt && $0.requestStamp != nil }
        #expect(!replies.isEmpty)
        #expect(try replies.map { try log.restoredRequest(forReplySeq: $0.seq) } == Array(sent.suffix(replies.count)))
    }
}
