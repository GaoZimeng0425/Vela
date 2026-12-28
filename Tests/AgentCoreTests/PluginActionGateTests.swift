import Foundation
import Testing
@testable import AgentCore

/// 插件动作自己的门控规则(ADR-0045 第 6 条)。单独选权限的几档见 `ActionPermissionTests`
@Suite("门控:插件动作", .timeLimit(.minutes(1)))
struct PluginActionGateTests {
    private typealias Tools = ApprovalChainTests.Tools
    private typealias Approver = ApprovalChainTests.Approver

    private let keeper = RuleProbe()

    private func gate(_ tools: Tools, _ approver: Approver, _ permissions: PermissionState) -> GatedExecutor {
        GatedExecutor(inner: tools, chain: .standard(), approver: approver, permissions: permissions)
    }

    /// 标准链漏接这条规则,插件动作就成了不用问直接做
    @Test("默认档下插件动作会问:卡上说让哪个插件做什么,键是插件加动作")
    func asksByDefault() async throws {
        let call = ToolCall(name: "plugin__slack__react", args: [:])
        let asks = keeper.asks(call)
        #expect(asks.map(\.ruleID) == ["plugin-action:slack/react"])
        #expect(asks.map(\.kind.scope) == ["插件「slack」的「react」"] && asks.first?.userChooses == true)
        #expect(asks.first?.question == "让插件「slack」做「react」?")
        let (tools, approver) = (Tools(), Approver(.denied))
        await #expect(throws: GateDenied.self) { _ = try await gate(tools, approver, PermissionState()).execute(call) }
        #expect(approver.asked.count == 1 && tools.ran.isEmpty)
    }

    @Test("MCP 工具不归它管,也没有单独选法")
    func serverToolsAreNotPluginActions() {
        let asks = keeper.asks(ToolCall(name: "mcp__plugin_slack__react", args: [:]))
        #expect(asks.map(\.ruleID) == ["mcp-tool:plugin_slack/react"])
        #expect(asks.first?.userChooses == false)
    }

    @Test("名字不合规范、参数太长、参数带不可见字符:直接拒,不问", arguments: [
        ("plugin__", "", "不合规范"),
        ("plugin__box", "", "不合规范"),
        ("plugin__box__", "", "不合规范"),
        ("plugin____go", "", "不合规范"),
        ("plugin__box__go", String(repeating: "x", count: 4_000), "太长"),
        ("plugin__box__go", "a\u{200B}b", "不可见"),
        ("plugin__box__go", "a\u{202E}b", "不可见"),
    ])
    func refusedWithoutAsking(name: String, text: String, reason: String) async throws {
        let (tools, approver) = (Tools(), Approver(.allowed))
        let result = try await gate(tools, approver, PermissionState())
            .execute(ToolCall(id: "", name: name, arguments: .object(["q": .string(text)])))
        #expect(!result.ok && result.detail.contains(reason), "\(result.detail)")
        #expect(approver.asked.isEmpty && tools.ran.isEmpty)
    }

    @Test("名字拼与拆:超长的截短补哈希、算高危,两个动作截短后分得开")
    func names() {
        #expect(PluginToolName.make(plugin: "box", action: "go") == "plugin__box__go")
        #expect(PluginToolName.split("plugin__box__a__b")?.action == "a__b")
        #expect(PluginToolName.split("mcp__box__go") == nil && MCPToolName.split("plugin__box__go") == nil)
        #expect(PluginToolName.allActions(of: "box") == "plugin__box__*")
        let long = String(repeating: "a", count: 63)
        let first = PluginToolName.make(plugin: "box", action: long + "a")
        let second = PluginToolName.make(plugin: "box", action: long + "b")
        #expect(first.count == 64 && first != second && PluginToolName.isShortened(first))
        #expect(PluginActionRule.isHighRisk(toolName: first) && !PluginActionRule.isHighRisk(toolName: "plugin__box__go"))
    }
}
