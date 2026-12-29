import Foundation
import Testing
@testable import AgentCore

/// 插件动作自己的门控规则(ADR-0045 第 6 条):从 `send_event` 的 `event` 参数认动作。单独选权限的几档见 `ActionPermissionTests`
@Suite("门控:插件动作", .timeLimit(.minutes(1)))
struct PluginActionGateTests {
    private typealias Tools = ApprovalChainTests.Tools
    private typealias Approver = ApprovalChainTests.Approver

    private let keeper = RuleProbe()

    private func gate(_ tools: any ToolExecuting, _ approver: Approver, _ permissions: PermissionState) -> GatedExecutor {
        GatedExecutor(inner: tools, chain: .unsandboxed(), approver: approver, permissions: permissions)
    }

    private static func send(_ event: String, _ arguments: JSONValue = .object([:])) -> ToolCall {
        ToolCall(id: "", name: EventTools.send, arguments: .object(["event": .string(event), "arguments": arguments]))
    }

    /// 标准链漏接这条规则,插件动作就成了不用问直接做
    @Test("默认档下插件动作会问:卡上说让哪个插件做什么,键是插件加动作,参数区只有 arguments")
    func asksByDefault() async throws {
        let call = Self.send("slack.react", .object(["emoji": .string("好")]))
        let asks = keeper.asks(call)
        #expect(asks.map(\.ruleID) == ["plugin-action:slack/react"])
        #expect(asks.map(\.kind.scope) == ["插件「slack」的「react」"] && asks.first?.userChooses == true)
        #expect(asks.first?.question == "让插件「slack」做「react」?")
        let detail = try #require(asks.first?.detail)
        #expect(detail.contains("emoji") && !detail.contains("slack.react"))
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

    @Test("认不出要发的事件:直接拒,不落到放行,选了直接允许、自动放行也一样", arguments: [
        "", "slack", "slack.", ".reply", "slack.reply.x", "Slack.reply", "slack .reply", "slack.re ply",
        "task.dispatch.x", "action.slack.reply",
    ])
    func unreadableEvent(event: String) async throws {
        let state = PermissionState(mode: .autoApprove)
        state.choose(.allow, for: "plugin-action:slack/reply")
        let (tools, approver) = (Tools(), Approver(.allowed))
        let result = try await gate(tools, approver, state).execute(Self.send(event))
        #expect(!result.ok && result.detail.contains("认不出"), "\(result.detail)")
        #expect(approver.asked.isEmpty && tools.ran.isEmpty)
        let bare = try await gate(tools, approver, state).execute(ToolCall(name: EventTools.send, args: [:]))
        #expect(!bare.ok && tools.ran.isEmpty)
    }

    @Test("arguments 不是对象、太长、带不可见字符:直接拒,不问", arguments: [
        (JSONValue.string("写坏了"), "不是 JSON 文本"),
        (JSONValue.string("[1]"), "不是对象"),
        (JSONValue.array([]), "不是对象"),
        (JSONValue.object(["q": .string(String(repeating: "x", count: 4_000))]), "太长"),
        (JSONValue.object(["q": .string("a\u{200B}b")]), "不可见"),
        (JSONValue.string(#"{"q":"a\u202Eb"}"#), "不可见"),
    ])
    func refusedWithoutAsking(arguments: JSONValue, reason: String) async throws {
        let (tools, approver) = (Tools(), Approver(.allowed))
        let result = try await gate(tools, approver, PermissionState()).execute(Self.send("box.go", arguments))
        #expect(!result.ok && result.detail.contains(reason), "\(result.detail)")
        #expect(approver.asked.isEmpty && tools.ran.isEmpty)
    }

    /// 发不出的事件不该先弹一张卡
    @Test("执行器说做不成的:不问用户,原因原样回去")
    func refusalBeforeAsking() async throws {
        let approver = Approver(.allowed)
        let tools = AllowlistedRefusing()
        let result = try await gate(tools, approver, PermissionState()).execute(Self.send("box.go"))
        #expect(!result.ok && result.detail == "发不出" && approver.asked.isEmpty)
    }

    private struct AllowlistedRefusing: ToolExecuting {
        let specs: [ToolSpec] = []
        func refusalBeforeGate(_: ToolCall) async -> ToolResult? { .failure("发不出") }
        func execute(_: ToolCall) async -> ToolResult { .success("不该走到") }
    }

    @Test("事件写法:一个点,两边各自的字符与长度;arguments 认对象、JSON 文本与没给")
    func names() {
        #expect(PluginEvent("slack.reply")?.plugin == "slack" && PluginEvent("a-1.Do_it-2")?.action == "Do_it-2")
        #expect(PluginEvent(String(repeating: "a", count: 33) + ".go") == nil)
        #expect(PluginEvent("a." + String(repeating: "a", count: 65)) == nil)
        let given = { (value: JSONValue?) in
            PluginEvent.arguments(of: ToolCall(id: "", name: EventTools.send,
                                               arguments: .object(value.map { ["arguments": $0] } ?? [:])))
        }
        #expect(given(nil) == .success(.object([:])) && given(.string(#"{"a":1}"#)) == given(.object(["a": .number(1)])))
        #expect(given(.string("[1]")) == .failure(.notObject) && given(.string("{")) == .failure(.notJSON))
        #expect(PluginActionRule.isHighRisk(action: "delete_file") && !PluginActionRule.isHighRisk(action: "go"))
    }
}
