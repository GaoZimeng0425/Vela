import AgentCore
import Foundation
import SessionCore
import Testing
@testable import Session

/// 运行器把落盘用的抹除器交给了循环(ADR-0026 第 22 节):系统提示词里有密钥样的文字时,重启后重写开头,不追加。
@MainActor
@Suite("MainAgentSystemPromptReload", .timeLimit(.minutes(1)))
struct MainAgentSystemPromptReloadTests {
    private static let redact: @Sendable (String) -> String = { $0.replacingOccurrences(of: "sk-abc123", with: "〔密钥〕") }
    private static let prompt = "接口令牌是 sk-abc123。"

    private func runner(_ model: any LanguageModel, _ sessions: AgentSessions) -> MainAgentRunner {
        MainAgentRunner(profile: AgentProfile(id: "main", summary: "主", systemPrompt: Self.prompt), model: model,
                        tools: LedgerQuickTools(), status: LedgerSilentPanel(), sessions: sessions, modelName: "glm")
    }

    @Test("重启接回后接着聊:发出去的系统提示词仍是原文,历史里没有追加的更新")
    func reloadRewritesHead() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("prompt-reload-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let first = LedgerScriptedModel([AssistantMessage(text: "好")])
        let sessions = try AgentSessions(root: root, warnings: { _ in }, textRedactor: Self.redact)
        let before = runner(first, sessions)
        await before.run(typed: "第一句")
        let session = try #require(before.session)
        await before.flush()
        await sessions.retire(session)

        let second = LedgerScriptedModel([AssistantMessage(text: "好")])
        let after = runner(second, try AgentSessions(root: root, warnings: { _ in }, textRedactor: Self.redact))
        await after.recover()
        await after.run(typed: "第二句")
        let request = try #require(second.requests.last)
        #expect(request.system == first.requests.last?.system)
        #expect(request.system.contains("sk-abc123"))
        #expect(!request.items.contains { if case .user(let text) = $0 { text.hasPrefix("<system-reminder>") } else { false } })
    }
}
