import AgentCore
import Foundation
import Testing
import TestWaits
@testable import Session

/// 门控执行器接真的放行中心(ADR-0025 第 9 节):超时、停止、撤下不记成拒绝;别处同意齐了的卡自己收
@MainActor
@Suite("审批:等卡与收卡", .timeLimit(.minutes(1)))
struct ApprovalWaitingTests {
    final class Tools: ToolExecuting, @unchecked Sendable {
        private let lock = NSLock()
        private var items: [ToolCall] = []
        let specs: [ToolSpec] = []
        var ran: [String] { lock.withLock { items.map { $0.string("command") ?? $0.name } } }
        func execute(_ call: ToolCall) async -> ToolResult {
            lock.withLock { items.append(call) }
            return .success("ok")
        }
    }

    enum Interruption: CaseIterable { case timeout, stop, withdraw }

    private let front = ToolCall(name: "press_key", args: ["key": "tab", "foreground": "true"])

    private func gated(_ tools: Tools, _ center: TaskCardApprover, _ taskID: String,
                       _ conversation: ConversationApprovals) -> GatedExecutor {
        GatedExecutor(inner: tools, chain: .standard(), approver: center.approver(for: taskID),
                      scene: { _ in GateScene(appName: "备忘录", appPID: 1) }, conversation: conversation)
    }

    private func shows(_ center: TaskCardApprover, _ ids: [String]) async -> Bool {
        await TestWaits.untilOnMain { center.pending.map(\.taskID).sorted() == ids }
    }

    @Test("前台卡超时、运行被停、撤下:都不记成拒绝,下一次还会问", arguments: Interruption.allCases)
    func interruptedIsNotDenied(how: Interruption) async throws {
        let timeouts = TaskCardApproverTests.ManualTimeouts()
        let center = TaskCardApprover(sleep: { await timeouts.wait($0) })
        let tools = Tools()
        let conversation = ConversationApprovals()
        let gate = gated(tools, center, "a", conversation)
        let first = Task { try await gate.execute(front) }
        #expect(await shows(center, ["a"]))
        await TestWaits.first(of: timeouts.$asked) { $0.count == 1 }
        switch how {
        case .timeout: timeouts.expire()
        case .stop: first.cancel()
        case .withdraw: center.withdraw(taskID: "a")
        }
        _ = await TestWaits.finished(first)
        #expect(conversation.entries.isEmpty && tools.ran.isEmpty)

        let second = Task { try await gate.execute(front) }
        #expect(await shows(center, ["a"]))
        center.answer(requestID: center.pending[0].requestID, decision: .allowed, from: .mac)
        #expect(try await TestWaits.result(second).ok)
        #expect(tools.ran == ["press_key"])
    }

    /// 与组装根同一种接法:记忆一变就复查挂着的卡
    private func wired() -> (center: TaskCardApprover, book: ConversationBook, settled: Settled) {
        let center = TaskCardApprover()
        let book = ConversationBook()
        let settled = Settled()
        center.onSettled = { settled.items.append(($0.taskID, $1)) }
        book.onChange { Task { @MainActor in center.recheckCovered() } }
        return (center, book, settled)
    }

    @MainActor
    final class Settled {
        var items: [(String, TaskCardApprover.Outcome)] = []
    }

    private func script(_ command: String) -> ToolCall { ToolCall(name: "run_script", args: ["command": command]) }

    @Test("别处的同类卡:这边点本次一直同意,那张自己收掉、重新裁决后执行")
    func coveredCardRunsWithoutAnswer() async throws {
        let (center, book, settled) = wired()
        let tools = Tools()
        let a = gated(tools, center, "a", book.current), b = gated(tools, center, "b", book.current)
        let first = Task { try await a.execute(script("rm x")) }
        #expect(await shows(center, ["a"]))
        let second = Task { try await b.execute(script("rm y")) }
        #expect(await shows(center, ["a", "b"]))
        center.answer(requestID: center.pending[0].requestID, decision: .session, from: .mac)
        #expect(try await TestWaits.result(first).ok)
        #expect(try await TestWaits.result(second).ok)
        #expect(tools.ran.sorted() == ["rm x", "rm y"] && center.pending.isEmpty)
        #expect(settled.items.map(\.1) == [.answered(.session, from: .mac), .covered])
    }

    @Test("只同意了一半的不收:卡还挂着,没执行")
    func halfCoveredStays() async throws {
        let (center, book, settled) = wired()
        let tools = Tools()
        let a = gated(tools, center, "a", book.current), b = gated(tools, center, "b", book.current)
        let first = Task { try await a.execute(script("rm x")) }
        #expect(await shows(center, ["a"]))
        let second = Task { try await b.execute(script("rm y && sudo ls")) }
        #expect(await shows(center, ["a", "b"]))
        center.answer(requestID: center.pending[0].requestID, decision: .session, from: .mac)
        #expect(try await TestWaits.result(first).ok)
        center.recheckCovered()
        #expect(center.pending.map(\.taskID) == ["b"] && settled.items.count == 1)
        #expect(tools.ran == ["rm x"])
        second.cancel()
        _ = await TestWaits.finished(second)
    }
}
