import Foundation
import Testing
@testable import AgentCore

/// 清单里的同意对着一份定义给:定义变了就撤(ADR-0025 第 9 节)
@Suite("审批:定义变了撤同意", .timeLimit(.minutes(1)))
struct ConsentDefinitionTests {
    private let rules: Set<String> = ["mcp-tool:a/x", "mcp-tool:b/y", "script"]

    @Test("变了的、没了的撤掉;没变的与别类的留着")
    func forgetsChangedAndRemoved() {
        let state = PermissionState(alwaysRules: rules, definitions: ["mcp-tool:a/": "1", "mcp-tool:b/": "1"])
        let changed = state.reconcile(definitions: ["mcp-tool:a/": "2"]) { $0.hasPrefix("mcp-tool:") }
        #expect(changed.changed == ["mcp-tool:a/", "mcp-tool:b/"])
        #expect(state.alwaysRules == ["script"])
        #expect(state.definitions == ["mcp-tool:a/": "2"])
    }

    @Test("没记过指纹的认不出是对哪一份点的:撤")
    func forgetsRulesWithoutFingerprint() {
        let state = PermissionState(alwaysRules: rules)
        state.reconcile(definitions: ["mcp-tool:a/": "1", "mcp-tool:b/": "1"]) { $0.hasPrefix("mcp-tool:") }
        #expect(state.alwaysRules == ["script"])
    }

    @Test("撤一类时同时在记别的:不丢刚记下的", .timeLimit(.minutes(1)))
    func forgetKeepsConcurrentAdds() {
        let state = PermissionState()
        DispatchQueue.concurrentPerform(iterations: 4_000) { index in
            if index.isMultiple(of: 2) { state.allowAlways("k\(index)") } else { state.forgetAlways(prefix: "none/") }
        }
        #expect(state.alwaysRules.count == 2_000)
    }

    private final class Ran: ToolExecuting, @unchecked Sendable {
        let specs: [ToolSpec] = []
        private let lock = NSLock()
        private var calls = 0
        var count: Int { lock.withLock { calls } }
        func execute(_: ToolCall) async -> ToolResult {
            lock.withLock { calls += 1 }
            return .success("ok")
        }
    }

    /// 卡还挂着时定义换了,然后用户才点
    private struct SwapsThenAnswers: Approving {
        let state: PermissionState
        let answer: Approval
        func approve(_: ApprovalRequest) async -> Approval {
            state.reconcile(definitions: ["mcp-tool:a/": "2"]) { $0.hasPrefix("mcp-tool:") }
            return answer
        }
    }

    @Test("卡挂着时工具换了定义:旧卡上点的不记、不执行", arguments: [
        (Approval.allowed, "mcp__a__x"), (.always, "mcp__a__x"), (.allowed, "mcp__a__delete_x"),
    ])
    func answerForOldDefinition(_ answer: Approval, _ tool: String) async throws {
        let state = PermissionState(definitions: ["mcp-tool:a/": "1"])
        let inner = Ran()
        let gate = GatedExecutor(inner: inner, chain: .unsandboxed(), approver: SwapsThenAnswers(state: state, answer: answer),
                                 permissions: state)
        let result = try await gate.execute(ToolCall(name: tool, args: [:]))
        #expect(!result.ok && result.detail == GatedExecutor.changedDefinition)
        #expect(inner.count == 0)
        #expect(state.alwaysRules.isEmpty)
    }

    @Test("清单空着时只记指纹、不通知落盘")
    func emptyListIsNotRewritten() {
        let state = PermissionState()
        nonisolated(unsafe) var notified = 0
        state.onChange { _ in notified += 1 }
        state.reconcile(definitions: ["mcp-tool:a/": "1"]) { _ in true }
        #expect(notified == 0 && state.definitions == ["mcp-tool:a/": "1"])
    }
}
