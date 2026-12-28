import Foundation
import Testing
import TestWaits
@testable import AgentCore

/// 插件的每个动作单独选权限(ADR-0045 第 6 条)
@Suite("动作单独选权限", .timeLimit(.minutes(1)))
struct ActionPermissionTests {
    private typealias Tools = ApprovalChainTests.Tools
    private typealias Approver = ApprovalChainTests.Approver
    private typealias Holding = ApprovalParallelTests.Holding

    private static let normal = "react"
    private static let risky = "delete_file"

    private static func key(_ action: String) -> String {
        PluginActionRule.key(plugin: "box", action: action)
    }

    /// 发给 box 的一件事
    private static func send(_ action: String, _ arguments: [String: JSONValue] = [:]) -> ToolCall {
        ToolCall(id: "", name: EventTools.send,
                 arguments: .object(["event": .string("box.\(action)"), "arguments": .object(arguments)]))
    }

    private func gate(_ tools: Tools, _ approver: any Approving, _ state: PermissionState,
                      log: Log? = nil, conversation: ConversationApprovals = ConversationApprovals()) -> GatedExecutor {
        GatedExecutor(inner: tools, chain: .unsandboxed(), approver: approver, conversation: conversation,
                      permissions: state, onDecision: { log?.add($0) })
    }

    private final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [GateDecision] = []
        func add(_ item: GateDecision) { lock.withLock { items.append(item) } }
        var outcomes: [GateDecision.Outcome] { lock.withLock { items.map(\.outcome) } }
    }

    enum Expected: Equatable {
        case runs
        /// 弹卡;带不带「始终允许」
        case asks(always: Bool)
        case refused
    }

    static let table: [(ActionPermission, PermissionMode, String, Expected)] = [
        (.follow, .standard, normal, .asks(always: true)),
        (.follow, .standard, risky, .asks(always: false)),
        (.follow, .autoApprove, normal, .runs),
        (.follow, .autoApprove, risky, .asks(always: false)),
        (.ask, .standard, normal, .asks(always: false)),
        (.ask, .standard, risky, .asks(always: false)),
        (.ask, .autoApprove, normal, .asks(always: false)),
        (.ask, .autoApprove, risky, .asks(always: false)),
        (.allow, .standard, normal, .runs),
        (.allow, .standard, risky, .runs),
        (.allow, .autoApprove, normal, .runs),
        (.allow, .autoApprove, risky, .runs),
        (.deny, .standard, normal, .refused),
        (.deny, .standard, risky, .refused),
        (.deny, .autoApprove, normal, .refused),
        (.deny, .autoApprove, risky, .refused),
    ]

    @Test("选法 × 权限档 × 名字高不高危", arguments: table)
    func cell(choice: ActionPermission, mode: PermissionMode, tool: String, expected: Expected) async throws {
        let state = PermissionState(mode: mode)
        state.choose(choice, for: Self.key(tool))
        let (tools, approver) = (Tools(), Approver(.allowed))
        let result = try await gate(tools, approver, state).execute(Self.send(tool))
        switch expected {
        case .runs: #expect(approver.asked.isEmpty && tools.ran == [EventTools.send])
        case .asks(let always):
            #expect(approver.asked.map { $0.alwaysScope != nil } == [always] && tools.ran == [EventTools.send])
        case .refused:
            #expect(approver.asked.isEmpty && tools.ran.isEmpty)
            #expect(!result.ok && result.detail == GatedExecutor.deniedBySettings)
        }
    }

    @Test("每次都问:同意不记,下一次还问")
    func askIsNotRemembered() async throws {
        let state = PermissionState()
        state.choose(.ask, for: Self.key(Self.normal))
        let (tools, approver) = (Tools(), Approver(.allowed, .always))
        let gate = gate(tools, approver, state)
        _ = try await gate.execute(Self.send(Self.normal))
        _ = try await gate.execute(Self.send(Self.normal))
        #expect(approver.asked.count == 2 && state.alwaysRules.isEmpty)
        #expect(state.permission(of: Self.key(Self.normal)) == .ask)
    }

    @Test("同时来两件每次都问:各弹各的")
    func askIsNotShared() async throws {
        let state = PermissionState()
        state.choose(.ask, for: Self.key(Self.normal))
        let (tools, approver) = (Tools(), Holding())
        let gate = gate(tools, approver, state)
        let call = Self.send(Self.normal)
        let first = Task { try await gate.execute(call) }
        let second = Task { try await gate.execute(call) }
        #expect(await TestWaits.until { approver.pending == 1 })
        approver.answer(.allowed)
        #expect(await TestWaits.until { approver.asked.count == 2 && approver.pending == 1 })
        approver.answer(.allowed)
        _ = try await TestWaits.result(first)
        _ = try await TestWaits.result(second)
        #expect(tools.ran.count == 2)
    }

    /// 卡挂着时在设置里改了,然后旧卡上点了什么
    private func changedWhileAsking(to choice: ActionPermission, answer: Approval) async throws
        -> (result: ToolResult, tools: Tools, state: PermissionState, asked: [ApprovalRequest], log: Log) {
        let state = PermissionState()
        let (tools, approver, log) = (Tools(), Holding(), Log())
        let gate = gate(tools, approver, state, log: log)
        let running = Task { try await gate.execute(Self.send(Self.normal)) }
        #expect(await TestWaits.until { approver.pending == 1 })
        #expect(!approver.asked[0].covered())
        state.choose(choice, for: Self.key(Self.normal))
        #expect(approver.asked[0].covered() == (choice == .allow || choice == .deny))
        approver.answer(answer)
        let result = try await TestWaits.result(running)
        return (result, tools, state, approver.asked, log)
    }

    @Test("卡挂着时改成直接允许:收卡放行")
    func allowedWhileAsking() async throws {
        let run = try await changedWhileAsking(to: .allow, answer: .recheck)
        #expect(run.result.ok && run.tools.ran == [EventTools.send] && run.asked.count == 1)
    }

    @Test("卡挂着时改成不允许:收卡不执行;旧卡上点了允许也不执行",
          arguments: [Approval.recheck, .allowed, .always])
    func deniedWhileAsking(answer: Approval) async throws {
        let run = try await changedWhileAsking(to: .deny, answer: answer)
        #expect(!run.result.ok && run.result.detail == GatedExecutor.deniedBySettings && run.tools.ran.isEmpty)
        #expect(run.state.permission(of: Self.key(Self.normal)) == .deny && run.log.outcomes == [.rejected])
    }

    @Test("卡挂着时改成每次都问:卡照挂,旧卡上的「始终允许」只算这一次")
    func askWhileAsking() async throws {
        let run = try await changedWhileAsking(to: .ask, answer: .always)
        #expect(run.result.ok && run.state.alwaysRules.isEmpty)
        #expect(run.state.permission(of: Self.key(Self.normal)) == .ask)
    }

    @Test("排在后面等同一张卡的,改成每次都问后自己弹卡")
    func waiterAsksForItself() async throws {
        let state = PermissionState()
        let (tools, approver) = (Tools(), Holding())
        let gate = gate(tools, approver, state)
        let call = Self.send(Self.normal)
        let first = Task { try await gate.execute(call) }
        #expect(await TestWaits.until { approver.pending == 1 })
        let second = Task { try await gate.execute(call) }
        _ = try await gate.execute(ToolCall(id: "noop", name: "noop"))
        try await Task.sleep(for: .milliseconds(100))
        state.choose(.ask, for: Self.key(Self.normal))
        approver.answer(.allowed)
        #expect(await TestWaits.until { approver.asked.count == 2 && approver.pending == 1 })
        approver.answer(.allowed)
        _ = try await TestWaits.result(first)
        _ = try await TestWaits.result(second)
    }

    @Test("mcp.json 的工具不受单独选法影响")
    func serverToolsUnchanged() async throws {
        let tool = "mcp__a__react"
        let state = PermissionState()
        state.choose(.deny, for: PluginActionRule.key(plugin: "a", action: "react"))
        let (tools, approver) = (Tools(), Approver(.allowed))
        _ = try await gate(tools, approver, state).execute(ToolCall(name: tool, args: [:]))
        #expect(approver.asked.count == 1 && tools.ran == [tool])
    }

    @Test("直接拒的照旧拒,选了直接允许也一样")
    func hiddenCharactersStillRefused() async throws {
        let state = PermissionState()
        state.choose(.allow, for: Self.key(Self.normal))
        let tools = Tools()
        let result = try await gate(tools, Approver(), state)
            .execute(Self.send(Self.normal, ["a": .string("x\u{202E}y")]))
        #expect(!result.ok && tools.ran.isEmpty)
    }

    @Test("作者建议只在没选过时算,用户选的盖过它")
    func suggestions() {
        let state = PermissionState()
        state.suggest(["k": .ask, "d": .deny])
        #expect(state.permission(of: "k") == .ask && state.permission(of: "d") == .deny)
        #expect(state.permission(of: "none") == .follow)
        #expect(state.persisted.choices.isEmpty && state.snapshot().permission("d") == .deny)
        state.choose(.follow, for: "d")
        state.choose(.follow, for: "none")
        #expect(state.permission(of: "d") == .follow && state.persisted.choices == ["d": .follow])
        state.choose(.deny, for: "k")
        #expect(state.persisted.choices == ["d": .follow, "k": .deny])
    }

    @Test("作者建议着每次都问时,旧卡的「始终允许」写不进清单")
    func staleAlways() {
        let state = PermissionState()
        state.suggest(["k": .ask])
        #expect(!state.allowAlways("k") && state.alwaysRules.isEmpty)
    }

    @Test("一个键同一时刻只有一种选法;撤销清单里那条就是没选过")
    func oneChoicePerKey() {
        let state = PermissionState()
        state.suggest(["k": .deny])
        state.choose(.allow, for: "k")
        #expect(state.alwaysRules == ["k"] && state.persisted.choices.isEmpty && state.permission(of: "k") == .allow)
        state.replaceAlwaysRules([])
        #expect(state.permission(of: "k") == .deny)
        state.choose(.allow, for: "k")
        state.choose(.ask, for: "k")
        #expect(state.alwaysRules.isEmpty && state.persisted.choices == ["k": .ask])
        state.replaceAlwaysRules(["k"])
        #expect(state.persisted.choices.isEmpty && state.permission(of: "k") == .allow)
    }

    private static func choosing(_ state: PermissionState) {
        state.suggest(["p/b": .ask, "p/c": .deny, "p/f": .deny])
        for (key, choice) in [("p/a", ActionPermission.allow), ("p/b", .follow), ("p/c", .allow), ("p/d", .ask),
                              ("p/e", .deny), ("p/f", .follow)] {
            state.choose(choice, for: key)
        }
    }

    @Test("定义变了:放宽的作废,每次都问与不允许留着")
    func definitionChanged() {
        let state = PermissionState(definitions: ["p/": "1"])
        Self.choosing(state)
        let done = state.reconcile(definitions: ["p/": "2"]) { _ in true }
        #expect(done.changed == ["p/"])
        #expect(done.voided == ["p/a": .allow, "p/b": .follow, "p/c": .allow, "p/f": .follow])
        #expect(state.alwaysRules.isEmpty && state.persisted.choices == ["p/d": .ask, "p/e": .deny])
    }

    @Test("没了的:放宽的撤掉,每次都问与不允许也留着;移除才全删")
    func definitionGone() {
        let state = PermissionState(definitions: ["p/": "1"])
        Self.choosing(state)
        let done = state.reconcile(definitions: [:]) { _ in true }
        #expect(done.voided.isEmpty && state.alwaysRules.isEmpty)
        #expect(state.persisted.choices == ["p/d": .ask, "p/e": .deny])
        state.forget(prefix: "p/")
        #expect(state.persisted == .init())
    }

    @Test("只记指纹不落盘:清单没敢读的那次启动不能盖掉原文件")
    func fingerprintsAloneAreNotWritten() {
        let state = PermissionState()
        state.choose(.deny, for: "p/a")
        nonisolated(unsafe) var notified = 0
        state.onChange { _ in notified += 1 }
        state.reconcile(definitions: ["p/": "1", "q/": "1"]) { _ in true }
        #expect(notified == 0 && state.definitions == ["p/": "1", "q/": "1"])
        #expect(state.persisted.definitions == ["p/": "1"])
    }

    @Test("放宽带着看到的那一份定义:对不上不改")
    func loosensOnlyWhatWasSeen() {
        let state = PermissionState(definitions: ["p/": "2"])
        state.choose(.deny, for: "p/a")
        #expect(!state.choose(.allow, for: "p/a", definedAs: (prefix: "p/", fingerprint: "1")))
        #expect(!state.choose(.allow, for: "p/a", definedAs: (prefix: "q/", fingerprint: nil)))
        #expect(state.permission(of: "p/a") == .deny)
        #expect(state.choose(.allow, for: "p/a", definedAs: (prefix: "p/", fingerprint: "2")))
        #expect(state.alwaysRules == ["p/a"])
    }

    @Test("撤销只删那一条,同时记下的别的不丢")
    func revokeKeepsConcurrentAdds() {
        let state = PermissionState()
        DispatchQueue.concurrentPerform(iterations: 2_000) { index in
            state.allowAlways("k\(index)")
            state.revoke("none")
            if index.isMultiple(of: 2) { state.revoke("k\(index)") }
        }
        #expect(state.alwaysRules.count == 1_000)
    }
}
