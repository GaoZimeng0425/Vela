import AgentCore
import Foundation
import SessionCore
import Testing
import TestTempRoot
@testable import Session

/// 用量的每日账(ADR-0071):从会话记录数出来,不重复、不变小、按模型分开
@Suite("用量的每日账", .timeLimit(.minutes(1)))
struct UsageDaysTests {
    private func book() -> URL { TestTempRoot.url.appendingPathComponent("usage-days-\(UUID().uuidString).json") }

    /// 一场一问一答的对话,每个模型答一轮,各用 100 进 10 出
    private func dialogue(_ sessions: AgentSessions, models: [String]) async throws -> SessionLog {
        let session = try sessions.create(kind: AgentSessions.dialogueKind, model: models.first)
        for (turn, model) in zip(1..., models) {
            try session.append(.turnStart(TurnStartData(turn: turn)))
            try session.append(.stepStart(StepStartData(turn: turn, step: 1)))
            try session.append(.userMessage(UserMessage(id: "u\(turn)", content: [.text(TextBlock(text: "问"))], source: .user)), surfaceOp: .append)
            try session.append(.assistantMessage(AssistantMessageData(
                turn: turn, step: 1,
                message: SessionCore.AssistantMessage(id: "a\(turn)", content: [.text(TextBlock(text: "答"))],
                                                      source: ModelMessageSource(provider: "vela", model: model)),
                stream: [], usage: SessionRequestAssembly.usage(AgentCore.TokenUsage(input: 100, output: 10)))), surfaceOp: .append)
            try session.append(.stepEnd(StepEndData(turn: turn, step: 1)))
            try session.append(.turnEnd(TurnEndData(turn: turn, reason: .completed)))
        }
        _ = try await sessions.store.flush(session)
        return session
    }

    private func total(_ rows: [UsageRow]) -> Int { rows.reduce(0) { $0 + $1.tally.total } }

    @Test("从旧消息另开一条对话:带过去的旧回复不再算一遍,开着时、关掉后都一样")
    func forkCountsOnce() async throws {
        let (sessions, root) = try tempSessions("usage-fork")
        defer { try? FileManager.default.removeItem(at: root) }
        let old = try await dialogue(sessions, models: ["a"])
        let child = try sessions.fork(old, boundary: try #require(old.snapshotEvents().last).seq)
        _ = try await sessions.store.flush(child)

        let live = UsageDays(url: book())
        await live.recount(from: sessions)
        #expect(total(await live.rows()) == 110)

        await sessions.retire(child)
        await sessions.retire(old)
        let cold = UsageDays(url: book())
        await cold.recount(from: sessions)
        #expect(total(await cold.rows()) == 110)
    }

    @Test("会话清掉、重启之后再算:那天的数不变小")
    func survivesPrune() async throws {
        let (sessions, root) = try tempSessions("usage-prune")
        defer { try? FileManager.default.removeItem(at: root) }
        let gone = try await dialogue(sessions, models: ["a"])
        await sessions.retire(try await dialogue(sessions, models: ["a"]))
        let url = book()
        await UsageDays(url: url).recount(from: sessions)
        await sessions.discard(gone)

        let reborn = UsageDays(url: url)
        await reborn.recount(from: sessions)
        #expect(total(await reborn.rows()) == 220)
    }

    @Test("一天里换过模型:各算各的")
    func splitsModels() async throws {
        let (sessions, root) = try tempSessions("usage-models")
        defer { try? FileManager.default.removeItem(at: root) }
        await sessions.retire(try await dialogue(sessions, models: ["a", "b", "b"]))
        let days = UsageDays(url: book())
        await days.recount(from: sessions)
        let rows = await days.rows()
        #expect(rows.map(\.model) == ["a", "b"])
        #expect(rows.map(\.tally.total) == [110, 220])
        #expect(rows.allSatisfy { $0.use == .dialogue })
    }
}
