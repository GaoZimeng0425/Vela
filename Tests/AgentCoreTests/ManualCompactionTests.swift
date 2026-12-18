import Foundation
import Testing
@testable import AgentCore

/// 手动压缩(对话窗口 /compact):不看触发线、能压的都压;账太短没东西可压时原样交回;不受摘要失败退避限制。
@Suite("手动压缩", .timeLimit(.minutes(1)))
struct ManualCompactionTests {
    typealias DraftModel = SummaryCompactionTests.DraftModel

    private let envelope = RequestEnvelope(system: "sys", tools: [ToolSpec(name: "shell", description: "跑", parameters: [])])

    private static func text(_ n: Int, _ count: Int = 1_000) -> String { "第\(n)条" + String(repeating: "字", count: count) }

    /// 六条长用户话:窗口 20000 时没到触发线,保留尾部之前有东西可压。
    private func sixLongUsers() -> Conversation {
        Conversation(items: (1...6).map { .user(Self.text($0)) })
    }

    private func compactor(_ model: DraftModel, window: Int = 20_000) -> SummaryCompaction {
        SummaryCompaction(slimming: ToolResultSlimming(budget: ContextBudget(windowTokens: window)), model: model, modelName: "cheap")
    }

    @Test("落盘写法是 manual")
    func rawValue() throws {
        #expect(CompactionReason.manual.rawValue == "manual")
        let data = try JSONEncoder().encode(CompactionStart(reason: .manual))
        #expect(try JSONDecoder().decode(CompactionStart.self, from: data).reason == .manual)
    }

    @Test("没到触发线:例行检查不压,手动照压,四条的开始记 manual")
    func manualIgnoresTrigger() async throws {
        let model = DraftModel([.success(SummaryCompactionTests.goodDraft)])
        let ledger = sixLongUsers()
        let compaction = compactor(model)
        #expect(await compaction.compact(ledger, envelope: envelope) == ledger)
        #expect(model.requests.isEmpty)
        let out = await compaction.compact(ledger, envelope: envelope, reason: .manual)
        let added = Array(out.entries.dropFirst(ledger.entries.count))
        #expect(added.count == 4)
        guard case .compactionStart(let start)? = added.first?.kind, case .compactionEnd(let end)? = added.last?.kind else {
            Issue.record("形状不对:\(added.map(\.kind))"); return
        }
        #expect(start.reason == .manual)
        #expect(end.failure == nil)
        let view = out.compactedForModel()
        #expect(view.first == .user(CheckpointTemplate.render(SummaryCompactionTests.goodDraft)))
        #expect(view.count < ledger.entries.count)  // 检查点 + 保留尾部
        #expect(view.last == .user(Self.text(6)))
    }

    @Test("账太短:保留尾部之前没东西,手动也原样交回、不调模型")
    func nothingToCompact() async {
        let model = DraftModel([.success(SummaryCompactionTests.goodDraft)])
        let ledger = Conversation(items: [.user("短"), .assistant(AssistantMessage(text: "好"))])
        #expect(await compactor(model).compact(ledger, envelope: envelope, reason: .manual) == ledger)
        #expect(model.requests.isEmpty)
        #expect(await compactor(model).compact(Conversation(), envelope: envelope, reason: .manual) == Conversation())
    }

    @Test("手动不受摘要失败退避限制:刚失败过、账没长,用户要压就再试")
    func manualSkipsBackoff() async {
        let model = DraftModel([.success("")])
        let compaction = compactor(model, window: 10_000)  // 十条超触发线,例行检查会试
        let failed = await compaction.compact(Conversation(items: (1...10).map { .user(Self.text($0)) }), envelope: envelope)
        #expect(model.requests.count == 2)
        _ = await compaction.compact(failed, envelope: envelope)
        #expect(model.requests.count == 2)
        _ = await compaction.compact(failed, envelope: envelope, reason: .manual)
        #expect(model.requests.count == 4)
    }

    @Test("瘦身也不看触发线:超阈值的工具结果照样瘦")
    func slimmingIgnoresTrigger() {
        let big = String(repeating: "x", count: 30_000)
        let ledger = Conversation(items: [
            .user("看"), .assistant(AssistantMessage(text: "", calls: [ToolCall(id: "c", name: "shell", args: [:])])),
            .toolResult(callID: "c", name: "shell", result: .success(big)),
        ])
        let slimmer = ToolResultSlimming(budget: ContextBudget(windowTokens: 1_000_000))
        #expect(!slimmer.check(ledger, envelope: envelope).triggered)
        let manual = slimmer.check(ledger, envelope: envelope, reason: .manual)
        #expect(manual.triggered)
        #expect(manual.slimmedSeqs == [3])
    }
}
