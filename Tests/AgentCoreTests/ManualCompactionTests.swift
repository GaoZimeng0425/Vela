import Foundation
import Testing
import SessionCore
@testable import AgentCore

/// 手动压缩(对话窗口 /compact):不看触发线、能压的都压;历史太短没东西可压时不调模型;不受摘要失败退避限制。
@Suite("手动压缩", .timeLimit(.minutes(1)))
struct ManualCompactionTests {

    // AgentCore 与 SessionCore 都有 `AssistantMessage`、`TokenUsage`:这里说的是 provider 层那一对(AgentCore 的)
    typealias AssistantMessage = AgentCore.AssistantMessage
    typealias TokenUsage = AgentCore.TokenUsage
    typealias DraftModel = SummaryCompactionTests.DraftModel

    private let envelope = RequestEnvelope(system: "sys", tools: [ToolSpec(name: "shell", description: "跑", parameters: [])])

    private static func text(_ n: Int, _ count: Int = 1_000) -> String { "第\(n)条" + String(repeating: "字", count: count) }

    /// 六条长用户话:窗口 20000 时没到触发线,保留尾部之前有东西可压。
    private func sixLongUsers() throws -> SessionLog {
        try seededSession((1...6).map { .user(Self.text($0)) })
    }

    private func compactor(_ model: DraftModel, window: Int = 20_000) -> SummaryCompaction {
        SummaryCompaction(slimming: ToolResultSlimming(budget: ContextBudget(windowTokens: window)), model: model, modelName: "cheap")
    }

    @Test("原因的名字是 manual")
    func rawValue() {
        #expect(CompactionReason.manual.rawValue == "manual")
    }

    @Test("没到触发线:例行检查不压,手动照压;四条压缩事件的轮号是空的(两次运行之间做)")
    func manualIgnoresTrigger() async throws {
        let model = DraftModel([.success(SummaryCompactionTests.goodDraft)])
        let session = try sixLongUsers()
        let compaction = compactor(model)
        #expect(await compaction.compact(session, turn: 1, envelope: envelope, reason: .stepBoundary) == false)
        #expect(model.requests.isEmpty)
        #expect(await compaction.compact(session, turn: nil, envelope: envelope, reason: .manual))
        let added = Array(session.events.dropFirst(6))
        #expect(added.map(\.type) == ["compaction/start", "compaction/summary", "user/message", "compaction/end"])
        guard case .compactionStart(let start) = added[0].data, case .compactionEnd(let end)? = added.last?.data else { return }
        #expect(start.turn == nil && end.turn == nil)
        #expect(end.error == nil)
        let view = session.modelItems
        #expect(view.first == .user(CheckpointTemplate.render(SummaryCompactionTests.goodDraft)))
        #expect(view.count < 6)  // 检查点 + 保留尾部
        #expect(view.last == .user(Self.text(6)))
    }

    @Test("历史太短:保留尾部之前没东西,手动也不调模型")
    func nothingToCompact() async throws {
        let model = DraftModel([.success(SummaryCompactionTests.goodDraft)])
        let short = try seededSession([.user("短"), .assistant(AssistantMessage(text: "好"))])
        #expect(await compactor(model).compact(short, turn: nil, envelope: envelope, reason: .manual) == false)
        #expect(model.requests.isEmpty)
        let empty = try makeSession()
        #expect(await compactor(model).compact(empty, turn: nil, envelope: envelope, reason: .manual) == false)
        #expect(model.requests.isEmpty)
    }

    @Test("手动不受摘要失败退避限制:刚失败过、日志没长,用户要压就再试")
    func manualSkipsBackoff() async throws {
        let model = DraftModel([.success("")])
        let compaction = compactor(model, window: 10_000)  // 十条超触发线,例行检查会试
        let session = try seededSession((1...10).map { .user(Self.text($0)) })
        _ = await compaction.compact(session, turn: 1, envelope: envelope, reason: .stepBoundary)
        #expect(model.requests.count == 2)
        _ = await compaction.compact(session, turn: 1, envelope: envelope, reason: .stepBoundary)
        #expect(model.requests.count == 2)
        _ = await compaction.compact(session, turn: nil, envelope: envelope, reason: .manual)
        #expect(model.requests.count == 4)
    }

    @Test("瘦身也不看触发线:超阈值的工具结果照样瘦")
    func slimmingIgnoresTrigger() throws {
        let big = String(repeating: "x", count: 30_000)
        let session = try seededSession([
            .user("看"), .assistant(AssistantMessage(text: "", calls: [ToolCall(id: "c", name: "shell", args: [:])])),
            .toolResult(callID: "c", name: "shell", result: .success(big)),
        ])
        let slimmer = ToolResultSlimming(budget: ContextBudget(windowTokens: 1_000_000))
        #expect(!slimmer.check(session, envelope: envelope).triggered)
        let manual = slimmer.check(session, envelope: envelope, reason: .manual)
        #expect(manual.triggered)
        #expect(manual.slimmedSeqs == [try SessionSeq(3)])
    }
}
