import AgentCore
import Foundation
import SessionCore
import Testing
import TestWaits
@testable import Session

/// 同意记忆跟着谁、何时换(ADR-0025 第 9 节)
@MainActor
@Suite("审批:同意记忆的范围", .timeLimit(.minutes(5)))
struct ApprovalMemoryScopeTests {
    typealias AssistantMessage = AgentCore.AssistantMessage

    private let script = GateClass(key: "script-push", scope: "git push(不含强推、删分支)")

    private func runner(_ permissions: PermissionState, _ approvals: TaskCardApprover, _ tools: FakeWorkerTools)
        -> WorkerAgentRunner {
        WorkerAgentRunner(profile: .desktop, occupancy: ScreenOccupancy(),
                          model: ControlledModel([ControlledModel.call("run_script", ["command": "git push"]),
                                                  ControlledModel.say("好")]),
                          tools: tools, sensors: BlankScreenSensor(), approvals: approvals, permissions: permissions,
                          frontmostBundleID: { nil }, landing: { $0 }, modelName: "m")
    }

    private func task(_ id: String) -> WorkerTask {
        WorkerTask(taskID: id, kind: "desktop", instruction: "列一下", triggerSeq: 1, rootSeq: 1)
    }

    @Test("派活时绑了当前这场的任务:沿用里面的同意,不弹卡")
    func boundTaskUsesConsent() async {
        let permissions = PermissionState()
        permissions.conversations.current.remember([script], allowed: true)
        permissions.conversations.bind("t-1", to: permissions.conversations.current)
        let approvals = TaskCardApprover()
        let tools = FakeWorkerTools()
        let worker = runner(permissions, approvals, tools)
        let run = Task { await worker.run(task("t-1")) { _ in } }
        _ = await TestWaits.value(run)
        #expect(tools.executed == ["run_script"] && approvals.pending.isEmpty)
    }

    @Test("没人绑的任务(Webhook、定时起的)、旧对话派出的任务:拿不到现在这场的同意,照样弹卡", arguments: [false, true])
    func unboundOrOldTaskAsks(boundToOld: Bool) async {
        let permissions = PermissionState()
        let book = permissions.conversations
        if boundToOld {
            book.current.remember([script], allowed: true)
            book.bind("t-1", to: book.current)
            book.startConversation()
        }
        book.current.remember([script], allowed: true)
        let approvals = TaskCardApprover()
        let tools = FakeWorkerTools()
        let worker = runner(permissions, approvals, tools)
        let run = Task { await worker.run(task("t-1")) { _ in } }
        #expect(await TestWaits.untilOnMain { approvals.pending.map(\.taskID) == ["t-1"] })
        #expect(tools.executed.isEmpty)
        run.cancel()
        _ = await TestWaits.value(run)
    }

    private static let draft = CheckpointTemplate.sections.enumerated()
        .map { "## \($0.offset + 1). \($0.element)\n无" }.joined(separator: "\n")

    @Test("主 Agent:压缩不清同意,重新开始换一份空的、旧的那份作废")
    func compactKeepsStartOverClears() async throws {
        let (sessions, root) = try tempSessions("approval-scope")
        defer { try? FileManager.default.removeItem(at: root) }
        let permissions = PermissionState()
        let compaction = SummaryCompaction(
            slimming: ToolResultSlimming(budget: ContextBudget(windowTokens: 12_000)),
            model: LedgerScriptedModel([AssistantMessage(text: Self.draft)]), modelName: "cheap")
        let main = MainAgentRunner(model: LedgerScriptedModel([AssistantMessage(text: "好")]), tools: LedgerQuickTools(),
                                   status: LedgerSilentPanel(), sessions: sessions, modelName: "glm", feed: ChatFeed(),
                                   compactor: compaction, permissions: permissions)
        let long = String(repeating: "话", count: 1_200)
        await main.run(typed: "第一句" + long)
        let first = permissions.conversations.current
        first.remember([script], allowed: true)
        await main.run(typed: "第二句" + long)
        #expect(await main.compact() == .done)
        #expect(permissions.conversations.current === first && first.decision(for: "script-push") == true)

        #expect(await main.startOver() == .done)
        await main.run(typed: "新的一场")
        #expect(permissions.conversations.current !== first)
        #expect(permissions.conversations.current.entries.isEmpty && first.decision(for: "script-push") == nil)
    }
}
