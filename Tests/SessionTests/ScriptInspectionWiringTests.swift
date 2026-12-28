import AgentCore
import Foundation
import SessionCore
import Testing
import TestWaits
@testable import Session

/// 跑脚本前看内容的装配:主 Agent 与干活 Agent 两条链都查
@MainActor
@Suite("脚本内容检查:接线", .timeLimit(.minutes(1)))
struct ScriptInspectionWiringTests {
    private final class Tools: ToolExecuting, @unchecked Sendable {
        let specs = [ToolSpec(name: "run_script", description: "", parameters: [])]
        private let lock = NSLock()
        private var ran: [String] = []
        var executed: [String] { lock.withLock { ran } }
        func execute(_ call: ToolCall) async throws -> ToolResult {
            lock.withLock { ran.append(call.name) }
            return .success("ok")
        }
    }

    private static let inspect: @Sendable (String, Bool) async -> ScriptInspection = { command, knowsDirectory in
        guard command == "bash a.sh", knowsDirectory else { return .none }
        return ScriptInspection(hits: [.init(path: "~/a.sh", line: 1, risk: .delete, text: "rm -rf x")], fingerprint: "a")
    }

    private let model = ControlledModel([ControlledModel.call("run_script", ["command": "bash a.sh"]), ControlledModel.say("好")])

    private func expectCard(_ approvals: TaskCardApprover) async throws {
        let pending = await TestWaits.untilOnMain { !approvals.pending.isEmpty }
        #expect(pending)
        let card = try #require(approvals.pending.first)
        #expect(card.reason.contains("~/a.sh:1  rm -rf x"))
        approvals.answer(requestID: card.requestID, decision: .denied, from: .mac)
    }

    @Test("主 Agent:跑危险脚本弹卡,自动放行档也弹")
    func mainAgent() async throws {
        let tools = Tools()
        let approvals = TaskCardApprover()
        let main = MainAgentRunner(
            model: model, tools: tools, status: LedgerSilentPanel(), sessions: AgentSessions(), feed: ChatFeed(),
            approvals: approvals, permissions: PermissionState(mode: .autoApprove),
            desktop: DesktopAccess(inspectScripts: Self.inspect))
        let run = Task { await main.run(typed: "跑一下") }
        try await expectCard(approvals)
        #expect(await TestWaits.value(run) != nil)
        #expect(tools.executed.isEmpty)
    }

    @Test("干活 Agent:跑危险脚本弹卡,自动放行档也弹")
    func worker() async throws {
        let tools = Tools()
        let approvals = TaskCardApprover()
        let worker = WorkerAgentRunner(
            profile: .desktop, occupancy: ScreenOccupancy(), model: model, tools: tools, sensors: BlankScreenSensor(),
            approvals: approvals, permissions: PermissionState(mode: .autoApprove), frontmostBundleID: { nil }, landing: { $0 },
            modelName: "m", inspectScripts: Self.inspect)
        let task = WorkerTask(taskID: "t-1", kind: "desktop", instruction: "跑一下", triggerSeq: 1, rootSeq: 1)
        let run = Task { await worker.run(task) { _ in } }
        try await expectCard(approvals)
        #expect(await TestWaits.value(run) != nil)
        #expect(tools.executed.isEmpty)
    }
}
