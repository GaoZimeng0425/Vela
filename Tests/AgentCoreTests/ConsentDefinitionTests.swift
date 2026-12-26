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
        #expect(changed == ["mcp-tool:a/", "mcp-tool:b/"])
        #expect(state.alwaysRules == ["script"])
        #expect(state.definitions == ["mcp-tool:a/": "2"])
    }

    @Test("没记过指纹的认不出是对哪一份点的:撤")
    func forgetsRulesWithoutFingerprint() {
        let state = PermissionState(alwaysRules: rules)
        state.reconcile(definitions: ["mcp-tool:a/": "1", "mcp-tool:b/": "1"]) { $0.hasPrefix("mcp-tool:") }
        #expect(state.alwaysRules == ["script"])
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
