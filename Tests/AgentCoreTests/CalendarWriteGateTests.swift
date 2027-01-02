import Foundation
import Testing
@testable import AgentCore

/// 主 Agent 写系统日历的门控规则(ADR-0055 第 9 条):建、改跟随权限档,取消每次都问。单独选权限那套不归它
@Suite("门控:写日程", .timeLimit(.minutes(5)))
struct CalendarWriteGateTests {
    private typealias Tools = ApprovalChainTests.Tools
    private typealias Approver = ApprovalChainTests.Approver

    private let keeper = RuleProbe()

    private func gate(_ tools: any ToolExecuting, _ approver: Approver, _ permissions: PermissionState) -> GatedExecutor {
        GatedExecutor(inner: tools, chain: .unsandboxed(), approver: approver, permissions: permissions)
    }

    private static func call(_ name: String, _ arguments: JSONValue = .object([:])) -> ToolCall {
        ToolCall(id: "", name: name, arguments: arguments)
    }

    /// 标准链漏接这条规则,写日程就成了不用问直接写
    @Test("标准档下建、改、取消都会问:三个动作各记一类,参数原文上卡;取消的那件没有「始终允许」")
    func asksByDefault() {
        let add = keeper.asks(Self.call("calendar_add", .object(["title": .string("牙医"), "start": .string("明天 15:00")])))
        #expect(add.map(\.ruleID) == ["calendar-write:建日程"])
        #expect(add.first?.always == AlwaysRule(key: "calendar-write:建日程", scope: "建日程"))
        #expect(add.first?.question == "往系统日历里建这条日程?")
        let detail = add.first?.detail ?? ""
        #expect(detail.contains("牙医") && detail.contains("明天 15:00"))
        #expect(keeper.asks(Self.call("calendar_update", .object(["id": .string("e1")]))).map(\.ruleID) == ["calendar-write:改日程"])
        let cancel = keeper.asks(Self.call("calendar_cancel", .object(["id": .string("e1")])))
        #expect(cancel.map(\.ruleID) == ["calendar-write:取消日程"])
        #expect(cancel.first?.always == nil)
        #expect(cancel.first?.question == "取消这条日程?")
    }

    @Test("重复日程的某一次:卡上问的是「这一次」")
    func asksForOneOccurrence() {
        let id = JSONValue.object(["id": .string("e1\(CalendarWriteRule.occurrenceMarker)1800000000")])
        #expect(keeper.asks(Self.call("calendar_cancel", id)).first?.question == "取消重复日程里的这一次?")
        #expect(keeper.asks(Self.call("calendar_update", id)).first?.question == "改重复日程里的这一次?")
    }

    @Test("自动放行档:建、改不问;取消照样问")
    func autoApprove() async throws {
        let (tools, approver) = (Tools(), Approver(.allowed))
        let state = PermissionState(mode: .autoApprove)
        _ = try await gate(tools, approver, state).execute(Self.call("calendar_add"))
        _ = try await gate(tools, approver, state).execute(Self.call("calendar_update"))
        #expect(approver.asked.isEmpty && tools.ran == ["calendar_add", "calendar_update"])
        _ = try await gate(tools, approver, state).execute(Self.call("calendar_cancel"))
        #expect(approver.asked.count == 1)
    }

    @Test("「始终允许」建的不管改:各记一类;清单上写的名字认得出来")
    func alwaysIsPerAction() async throws {
        let (tools, approver) = (Tools(), Approver(.denied))
        let state = PermissionState()
        state.allowAlways("calendar-write:建日程")
        _ = try await gate(tools, approver, state).execute(Self.call("calendar_add"))
        #expect(approver.asked.isEmpty && tools.ran == ["calendar_add"])
        await #expect(throws: GateDenied.self) { _ = try await gate(tools, approver, state).execute(Self.call("calendar_update")) }
        #expect(approver.asked.count == 1 && tools.ran == ["calendar_add"])
        #expect(AlwaysRuleLabel.describe("calendar-write:建日程") == AlwaysRuleLabel(kind: "日程", target: "建日程"))
    }

    @Test("参数太长、带不可见字符:直接拒,不问", arguments: [
        (JSONValue.object(["title": .string(String(repeating: "x", count: 4_000))]), "太长"),
        (JSONValue.object(["title": .string("a\u{200B}b")]), "不可见"),
    ])
    func refusedWithoutAsking(arguments: JSONValue, reason: String) async throws {
        let (tools, approver) = (Tools(), Approver(.allowed))
        let result = try await gate(tools, approver, PermissionState()).execute(Self.call("calendar_add", arguments))
        #expect(!result.ok && result.detail.contains(reason), "\(result.detail)")
        #expect(approver.asked.isEmpty && tools.ran.isEmpty)
    }

    @Test("只读的两个日程工具与待办工具不归它管")
    func otherToolsPass() {
        for name in ["calendar_events", "calendar_free", "todo_add", "look"] {
            #expect(keeper.asks(ToolCall(name: name, args: [:])).isEmpty, "\(name)")
        }
    }
}
