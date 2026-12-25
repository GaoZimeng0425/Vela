import AgentCore
import Foundation
import SessionCore
import Testing
@testable import Session

/// 两层门控接进执行器链(ADR-0015 第 6 条):放行才动手、同应用只问一次、两条规则各问各的。
/// 工具是只记日志的假件,不碰任何应用
@MainActor
@Suite("前台操作放行", .timeLimit(.minutes(1)))
struct ForegroundApprovalTests {
    final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String] = []
        func add(_ s: String) { lock.withLock { items.append(s) } }
        var all: [String] { lock.withLock { items } }
    }

    struct Tools: ToolExecuting {
        let log: Log
        var specs: [ToolSpec] {
            ["press_key", "click", "type_text", "scroll", "open_app"].map { ToolSpec(name: $0, description: "", parameters: []) }
        }

        func execute(_ call: ToolCall) async -> ToolResult { log.add("run:\(call.name)"); return .success("ok") }
    }

    struct Approver: Approving {
        let log: Log
        var answer = Approval.allowed
        func approve(reason: String, alwaysRule: AlwaysRule?) async -> Approval {
            log.add("ask:\(alwaysRule?.key ?? "-")")
            return answer
        }
    }

    final class App: @unchecked Sendable {
        private let lock = NSLock()
        private var value = "备忘录"
        var name: String {
            get { lock.withLock { value } }
            set { lock.withLock { value = newValue } }
        }
    }

    private func chain(_ log: Log, app: App = App(), answer: Approval = .allowed, permissions: PermissionState? = nil,
                       bundleID: String = "com.apple.Notes") throws -> any ToolExecuting {
        let desktop = DesktopAccess(frontmostBundleID: { bundleID }, landingName: { app.name })
        let screen = ScreenSession(holder: .init(id: "t", label: "t"), occupancy: desktop.occupancy,
                                   observation: .never, context: nil)
        return agentExecutorChain(
            tools: Tools(log: log), desktop: desktop, screen: screen, observesScreen: false, gate: RuleTableGateKeeper(),
            approver: Approver(log: log, answer: answer), permissions: permissions,
            session: try AgentSessions().create(kind: AgentSessions.taskKind))
    }

    private let front = ToolCall(name: "press_key", args: ["key": "tab", "foreground": "true"])

    @Test("放行才动手;同一应用第二次不再问,换应用再问")
    func allowedOncePerApp() async throws {
        let log = Log()
        let app = App()
        let chain = try chain(log, app: app, permissions: PermissionState())
        _ = try await chain.execute(front)
        _ = try await chain.execute(front)
        app.name = "Safari"
        _ = try await chain.execute(front)
        #expect(log.all == ["ask:foreground:备忘录", "run:press_key", "run:press_key", "ask:foreground:Safari", "run:press_key"])
    }

    @Test("拒绝:抛 GateDenied,什么都没发生;没要前台的不问")
    func denied() async throws {
        let log = Log()
        let chain = try chain(log, answer: .denied)
        await #expect(throws: GateDenied.self) { try await chain.execute(front) }
        #expect(log.all == ["ask:-"])
        _ = try await chain.execute(ToolCall(name: "press_key", args: ["key": "tab"]))
        #expect(log.all == ["ask:-", "run:press_key"])
    }

    @Test("终端回车又要前台:两条规则各问各的;terminal-enter 始终允许不顶替前台")
    func twoRules() async throws {
        let enter = ToolCall(name: "press_key", args: ["key": "enter", "foreground": "true"])
        let both = Log()
        _ = try await chain(both, permissions: PermissionState(), bundleID: "com.apple.Terminal").execute(enter)
        #expect(both.all == ["ask:terminal-enter", "ask:foreground:备忘录", "run:press_key"])

        let listed = Log()
        let permissions = PermissionState()
        permissions.allowAlways("terminal-enter")
        _ = try await chain(listed, permissions: permissions, bundleID: "com.apple.Terminal").execute(enter)
        #expect(listed.all == ["ask:foreground:备忘录", "run:press_key"])
    }

    @Test("始终允许与自动放行:不再问")
    func alwaysAndAuto() async throws {
        let permissions = PermissionState()
        let first = Log()
        _ = try await chain(first, answer: .always, permissions: permissions).execute(front)
        let second = Log()
        _ = try await chain(second, permissions: permissions).execute(front)
        #expect(second.all == ["run:press_key"])

        let auto = PermissionState()
        auto.setMode(.autoApprove)
        let log = Log()
        _ = try await chain(log, permissions: auto).execute(front)
        #expect(log.all == ["run:press_key"])
    }

    @Test("先打开给用户看不问;之后对它动手要放行;动过手之后再带到前面要放行")
    func showAfterActing() async throws {
        let log = Log()
        let chain = try chain(log, permissions: PermissionState())
        let show = ToolCall(name: "open_app", args: ["name": "微信", "show": "true"])
        _ = try await chain.execute(show)
        _ = try await chain.execute(ToolCall(name: "press_key", args: ["key": "tab"]))
        _ = try await chain.execute(show)
        _ = try await chain.execute(ToolCall(name: "press_key", args: ["key": "tab"]))
        #expect(log.all == ["run:open_app", "ask:foreground:备忘录", "run:press_key", "ask:foreground:微信", "run:open_app",
                            "run:press_key"])
    }

    @Test("还不知道操作哪个应用:要了前台的也不弹卡、不执行")
    func unknownTargetNeverAsks() async throws {
        let log = Log()
        let chain = try chain(log, permissions: PermissionState())
        let empty = TaskTarget()
        let unknown = TaskTarget()
        unknown.noteUnknown(name: "Ghost")
        let calls = [
            front, ToolCall(name: "type_text", args: ["text": "x"]), ToolCall(name: "scroll", args: ["dy": "1"]),
            ToolCall(name: "click", args: ["x": "1", "y": "2", "move_cursor": "true"]),
        ]
        for (target, words) in [(empty, "还没看过屏幕"), (unknown, "没认出它的进程")] {
            for call in calls {
                let result = try await TaskTarget.$current.withValue(target) { try await chain.execute(call) }
                #expect(result.effect == .refused && result.detail.contains(words), "\(call.name) \(result.detail)")
            }
        }
        #expect(log.all.isEmpty)
        // 带 ref 的按元素属主走,不受影响
        let byRef = ToolCall(name: "click", args: ["ref": "e1"])
        _ = try await TaskTarget.$current.withValue(empty) { try await chain.execute(byRef) }
        #expect(log.all == ["run:click"])
    }

    @Test("只读规划档:挡在门控外,不问")
    func planning() async throws {
        let permissions = PermissionState()
        permissions.setMode(.readOnly)
        let log = Log()
        _ = try await chain(log, permissions: permissions).execute(front)
        #expect(log.all.isEmpty)
    }
}
