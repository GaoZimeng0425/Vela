import AgentCore
import Foundation
import SessionCore
import Testing
@testable import Session

/// 主 Agent 给记忆留的两个口(ADR-0024 4.9 第 2、10 条):检查点入账报给组装根、请求尾部带记忆目录。
/// ADR-0033 之后:检查点的出处是会话 id + 事件序号(第 11.6 节);历史请求的复原 = 日志折到那一步 + 请求头增量折叠,
/// 请求尾部记在 `vela/request-tail` 里(第 11.3 节)。
@MainActor
@Suite("主 Agent·记忆的口", .timeLimit(.minutes(5)))
struct MainAgentMemoryHooksTests {
    // AgentCore 与 SessionCore 都有 `AssistantMessage`:这里说的是 provider 层那个(AgentCore 的)
    typealias AssistantMessage = AgentCore.AssistantMessage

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

    /// 日志里的一条检查点(出处、原文),对得上就相等
    private struct SourcedCheckpoint: Equatable {
        let journalID: String
        let seq: Int
        let text: String
    }

    /// 日志里的检查点:compaction/summary 后面紧跟的那条替换进来的 user/message(ADR-0033 第 11.6 节)
    private static func checkpoints(in events: [SessionEvent], of sessionID: String) -> [SourcedCheckpoint] {
        var found: [SourcedCheckpoint] = []
        var index = 0
        while index + 1 < events.count {
            guard case .compactionSummary = events[index].data,
                  case .userMessage(let message) = events[index + 1].data,
                  events[index + 1].surfaceOp != nil, events[index + 1].surfaceOp != .append else {
                index += 1
                continue
            }
            found.append(SourcedCheckpoint(journalID: sessionID, seq: events[index + 1].seq.value,
                                           text: SessionRequestAssembly.text(of: message.content)))
            index += 2
        }
        return found
    }

    @Test("检查点入账即报一条:出处是这场会话的 id 与那条事件的序号,原文对得上;最后入账的检查点就是最后报的那条")
    func checkpointReportedWithItsSource() async throws {
        let (sessions, root) = try tempSessions("checkpoint-hook")
        defer { try? FileManager.default.removeItem(at: root) }
        let long = String(repeating: "话", count: 1_200)
        let compaction = SummaryCompaction(slimming: ToolResultSlimming(budget: ContextBudget(windowTokens: 8_000)),
                                           model: LedgerScriptedModel([AssistantMessage(text: Self.goodDraft)]), modelName: "cheap")
        let flow = makeMainRunner(LedgerScriptedModel([AssistantMessage(text: "好")]), sessions: sessions, compactor: compaction)
        var records: [CheckpointRecord] = []
        flow.onCheckpointRecorded = { records.append($0) }
        for n in 1...6 { await flow.run(typed: "第\(n)句" + long) }
        let session = try #require(flow.session)
        let journaled = Self.checkpoints(in: session.snapshotEvents(), of: session.id)
        #expect(journaled.count >= 2)
        #expect(records.map { SourcedCheckpoint(journalID: $0.journalID ?? "", seq: $0.ledgerSeq, text: $0.text) } == journaled)
        // 面上留着的最近一个检查点就是最后报的那条
        let events = session.snapshotEvents()
        let latest = events.last { event in
            guard case .userMessage = event.data, event.surfaceOp != nil, event.surfaceOp != .append else { return false }
            return true
        }
        #expect(latest?.seq.value == records.last?.ledgerSeq)
    }

    @Test("瘦身短版不算检查点:不报")
    func slimmingNotReported() async throws {
        let (sessions, root) = try tempSessions("slim-hook")
        defer { try? FileManager.default.removeItem(at: root) }
        let big = String(repeating: "长", count: 9_000)
        let model = LedgerScriptedModel([AssistantMessage(text: "", calls: [ToolCall(id: "c1", name: "shell", args: [:])]),
                                         AssistantMessage(text: "看完了")])
        let flow = makeMainRunner(model, sessions: sessions, tools: LedgerQuickTools(output: big),
                                  compactor: ToolResultSlimming(budget: ContextBudget(windowTokens: 6_000)))
        var reported = 0
        flow.onCheckpointRecorded = { _ in reported += 1 }
        await flow.run(typed: "看日志")
        let session = try #require(flow.session)
        // 瘦身短版是替换进来的 tool/result;压缩检查点没有
        let events = session.snapshotEvents()
        #expect(events.contains { event in
            guard case .toolResult = event.data, case .replace = event.surfaceOp else { return false }
            return true
        })
        #expect(events.contains { if case .compactionSummary = $0.data { return true } else { return false } } == false)
        #expect(reported == 0)
    }

    /// 回复那条之前生效的请求尾部(最后一条带记忆目录的 `vela/request-tail`)
    private static func catalog(before replySeq: SessionSeq, events: [SessionEvent]) -> String? {
        for event in events[..<replySeq.value].reversed() {
            guard case .plugin(let record) = event.data,
                  record.type == VelaRecordType.requestTail.rawValue,
                  case .object(let fields) = record.data,
                  case .string(let catalog)? = fields["memoryCatalog"] else { continue }
            return catalog
        }
        return nil
    }

    @Test("每次请求尾部带记忆目录;重启后按日志复原的历史请求(条目、目录、系统提示词)与当时发出的逐字相同")
    func catalogRestoredAfterRestart() async throws {
        let (sessions, root) = try tempSessions("catalog-restore")
        defer { try? FileManager.default.removeItem(at: root) }
        let model = LedgerScriptedModel([AssistantMessage(text: "好")])
        let catalog = ScriptedCatalog(["<vela:memory>\nt-1 2026-12-12 任务:扫下载\n</vela:memory>",
                                       "<vela:memory>\nn-00000a 2026-12-13 笔记:周五交周报\nt-1 2026-12-12 任务:扫下载\n</vela:memory>"])
        let flow = MainAgentRunner(model: model, tools: LedgerQuickTools(), status: LedgerSilentPanel(), sessions: sessions,
                                   modelName: "glm", feed: ChatFeed(), memoryCatalog: catalog)
        await flow.run(typed: "你好")
        await flow.run(typed: "上次那个呢")
        let sent = model.requests
        #expect(sent.count == 2)
        #expect(sent.allSatisfy { $0.runtimeContext?.hasPrefix("<vela:memory>") == true })
        #expect(sent[0].runtimeContext != sent[1].runtimeContext)

        // 重启后按日志复原:每条回复那一刻的历史与当时发出的逐字相同
        let session = try #require(flow.session)
        try await sessions.store.flush(session)
        await sessions.retire(session)
        let reborn = try AgentSessions(root: root) { _ in }
        let events = try await reborn.events(of: session.id)
        let replies = events.filter { event in
            guard case .assistantMessage = event.data, event.surfaceOp == .append else { return false }
            return true
        }
        #expect(replies.count == 2)
        // 日志的 surface 只在活日志上可读,复原历史请求要先把它接回内存
        let live = try #require(await reborn.open(session.id))
        for (index, reply) in replies.enumerated() {
            let items = try SessionRequestAssembly.items(before: reply.seq, in: live, events: events)
            #expect(items == sent[index].items, "第 \(index) 条回复的历史")
            #expect(Self.catalog(before: reply.seq, events: events) == sent[index].runtimeContext)
            #expect(systemPrompt(in: events) == sent[index].system)
        }
    }

    private func systemPrompt(in events: [SessionEvent]) -> String? {
        for event in events {
            if case .systemMessage(let data) = event.data { return SessionRequestAssembly.text(of: data.message.content) }
        }
        return nil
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

    @Test("压缩之后的回复按日志复原(含目录)与当时发出的逐字相同")
    func catalogRestoredAcrossCompactionAndRestart() async throws {
        let (sessions, root) = try tempSessions("catalog-compaction")
        defer { try? FileManager.default.removeItem(at: root) }
        let long = String(repeating: "话", count: 1_200)
        let model = LedgerScriptedModel([AssistantMessage(text: "好")])
        let compaction = SummaryCompaction(slimming: ToolResultSlimming(budget: ContextBudget(windowTokens: 8_000)),
                                           model: LedgerScriptedModel([AssistantMessage(text: Self.goodDraft)]), modelName: "cheap")
        let flow = MainAgentRunner(model: model, tools: LedgerQuickTools(), status: LedgerSilentPanel(), sessions: sessions,
                                   modelName: "glm", feed: ChatFeed(), memoryCatalog: ChangingCatalog(), compactor: compaction)
        for n in 1...7 { await flow.run(typed: "第\(n)句" + long) }
        let sent = model.requests
        #expect(sent.allSatisfy { $0.runtimeContext?.contains("<vela:memory>") == true })

        let session = try #require(flow.session)
        try await sessions.store.flush(session)
        await sessions.retire(session)
        let reborn = try AgentSessions(root: root) { _ in }
        let events = try await reborn.events(of: session.id)
        let compactedAt = try #require(events.last {
            if case .compactionEnd(let end) = $0.data { return end.error == nil } else { return false }
        }?.seq)
        let replies = events.filter { event in
            guard case .assistantMessage = event.data, event.surfaceOp == .append, event.seq > compactedAt else { return false }
            return true
        }
        #expect(!replies.isEmpty)
        let live = try #require(await reborn.open(session.id))
        for (offset, reply) in replies.enumerated() {
            let items = try SessionRequestAssembly.items(before: reply.seq, in: live, events: events)
            #expect(items == sent[sent.count - replies.count + offset].items, "压缩后第 \(offset) 条回复的历史")
            #expect(Self.catalog(before: reply.seq, events: events) == sent[sent.count - replies.count + offset].runtimeContext)
        }
    }
}
