import AgentCore
import Foundation
import SessionCore
import Testing
import TestTempRoot
@testable import Session

/// 两类 Agent 的运行器都把落盘用的抹除器交给了循环(ADR-0026 第 22 节):系统提示词里有密钥样的文字时,重读后重写开头,不追加。
@MainActor
@Suite("MainAgentSystemPromptReload", .timeLimit(.minutes(5)))
struct MainAgentSystemPromptReloadTests {
    private static let redact: @Sendable (String) -> String = { $0.replacingOccurrences(of: "sk-abc123", with: "〔密钥〕") }
    private static let prompt = "接口令牌是 sk-abc123。"

    private func runner(_ model: any LanguageModel, _ sessions: AgentSessions) -> MainAgentRunner {
        MainAgentRunner(profile: AgentProfile(id: "main", summary: "主", systemPrompt: Self.prompt), model: model,
                        tools: LedgerQuickTools(), status: LedgerSilentPanel(), sessions: sessions, modelName: "glm")
    }

    private func worker(_ model: any LanguageModel, _ sessions: AgentSessions) -> WorkerAgentRunner {
        WorkerAgentRunner(profile: AgentProfile(id: "w", summary: "干活", systemPrompt: Self.prompt, usesScreen: false),
                          occupancy: ScreenOccupancy(), model: model, tools: LedgerQuickTools(), sensors: LedgerQuietSensor(),
                          approvals: TaskCardApprover(), permissions: PermissionState(), frontmostBundleID: { nil },
                          landing: { $0 }, sessions: sessions)
    }

    @Test("重启接回后接着聊:发出去的系统提示词仍是原文,历史里没有追加的更新")
    func reloadRewritesHead() async throws {
        let root = TestTempRoot.url.appendingPathComponent("prompt-reload-\(UUID().uuidString)")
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
        #expect(!hasReminder(request))
    }

    @Test("干活 Agent 重启后接着做:发出去的系统提示词仍是原文,历史里没有追加的更新")
    func workerResumeRewritesHead() async throws {
        let root = TestTempRoot.url.appendingPathComponent("prompt-resume-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let first = LedgerScriptedModel([AssistantMessage(text: "好")])
        let task = WorkerTask(taskID: "t", kind: "w", instruction: "做事", triggerSeq: 1, rootSeq: 1)
        let done = await worker(first, try AgentSessions(root: root, warnings: { _ in }, textRedactor: Self.redact)).run(task) { _ in }

        let second = LedgerScriptedModel([AssistantMessage(text: "好")])
        let again = WorkerTask(taskID: "t", kind: "w", instruction: "做事", triggerSeq: 2, rootSeq: 1, round: 2,
                               resumes: try #require(done.journalID))
        let resumed = await worker(second, try AgentSessions(root: root, warnings: { _ in }, textRedactor: Self.redact))
            .run(again, notices: [userMessage(id: "more", text: "接着做")]) { _ in }
        #expect(resumed.journalID == done.journalID)
        let request = try #require(second.requests.last)
        #expect(request.system == first.requests.last?.system)
        #expect(request.system.contains("sk-abc123"))
        #expect(!hasReminder(request))
    }

    private func hasReminder(_ request: ModelRequest) -> Bool {
        request.items.contains { if case .user(let text) = $0 { text.hasPrefix("<system-reminder>") } else { false } }
    }
}
