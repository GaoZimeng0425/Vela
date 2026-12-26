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
        var shown = ShownMark()
        var specs: [ToolSpec] {
            ["press_key", "click", "type_text", "scroll", "open_app"].map { ToolSpec(name: $0, description: "", parameters: []) }
        }

        func execute(_ call: ToolCall) async -> ToolResult {
            // 与真 open_app 一样:带到前面了就记标记
            if ForegroundRequest.wantsShow(call) { shown.show(pid: 1, name: "备忘录") }
            log.add("run:\(call.name)")
            return .success("ok")
        }
    }

    /// 记下每张卡问的是什么:问话里点到的应用,或脚本、终端回车
    struct Approver: Approving {
        let log: Log
        var answer = Approval.allowed
        func approve(_ request: ApprovalRequest) async -> Approval {
            log.add("ask:\(request.alwaysScope ?? "高危")")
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
                       bundleID: String = "com.apple.Notes", shown: ShownMark = ShownMark(),
                       conversation: ConversationApprovals = ConversationApprovals()) throws -> any ToolExecuting {
        let desktop = DesktopAccess(frontmostBundleID: { bundleID }, landingName: { app.name }, landingPID: { 1 },
                                    shown: shown)
        let screen = ScreenSession(holder: .init(id: "t", label: "t"), occupancy: desktop.occupancy,
                                   observation: .never, context: nil)
        return agentExecutorChain(
            tools: Tools(log: log, shown: shown), desktop: desktop, screen: screen, observesScreen: false,
            approver: Approver(log: log, answer: answer), permissions: permissions, conversation: conversation,
            session: try AgentSessions().create(kind: AgentSessions.taskKind))
    }

    private let front = ToolCall(name: "press_key", args: ["key": "tab", "foreground": "true"])

    private let asked = "ask:任何应用的前台操作"

    @Test("放行才动手;一场对话只问一次,换应用也不再问")
    func allowedOncePerConversation() async throws {
        let log = Log()
        let app = App()
        let chain = try chain(log, app: app, permissions: PermissionState())
        _ = try await chain.execute(front)
        app.name = "Safari"
        _ = try await chain.execute(front)
        #expect(log.all == [asked, "run:press_key", "run:press_key"])
    }

    @Test("拒绝:任务不中止,什么都没发生,记住了下次不再弹卡;没要前台的不问")
    func denied() async throws {
        let log = Log()
        let chain = try chain(log, answer: .denied, permissions: PermissionState())
        let first = try await chain.execute(front)
        let second = try await chain.execute(front)
        #expect(first.effect == .refused && first.detail.contains("不让用前台"))
        #expect(second.effect == .refused)
        _ = try await chain.execute(ToolCall(name: "press_key", args: ["key": "tab"]))
        #expect(log.all == [asked, "run:press_key"])
    }

    @Test("终端回车又要前台:合成一张卡;terminal-enter 始终允许过就只问前台")
    func twoRules() async throws {
        let enter = ToolCall(name: "press_key", args: ["key": "enter", "foreground": "true"])
        let both = Log()
        _ = try await chain(both, permissions: PermissionState(), bundleID: "com.apple.Terminal").execute(enter)
        #expect(both.all == ["ask:在终端里按回车、任何应用的前台操作", "run:press_key"])

        let listed = Log()
        let permissions = PermissionState()
        permissions.allowAlways("terminal-enter")
        _ = try await chain(listed, permissions: permissions, bundleID: "com.apple.Terminal").execute(enter)
        #expect(listed.all == [asked, "run:press_key"])
    }

    @Test("始终允许与自动放行:不再问;按应用记的旧键对不上")
    func alwaysAndAuto() async throws {
        let permissions = PermissionState()
        let first = Log()
        _ = try await chain(first, answer: .always, permissions: permissions).execute(front)
        #expect(permissions.alwaysRules == ["foreground"])
        let second = Log()
        _ = try await chain(second, permissions: permissions).execute(front)
        #expect(second.all == ["run:press_key"])

        let old = Log()
        _ = try await chain(old, permissions: PermissionState(alwaysRules: ["foreground:备忘录"])).execute(front)
        #expect(old.all == [asked, "run:press_key"])

        let auto = PermissionState()
        auto.setMode(.autoApprove)
        let log = Log()
        _ = try await chain(log, permissions: auto).execute(front)
        #expect(log.all == ["run:press_key"])
    }

    @Test("先打开给用户看不问;之后对它动手要同意;同意过前台,再带到前面不问")
    func showAfterActing() async throws {
        let log = Log()
        let chain = try chain(log, permissions: PermissionState())
        let show = ToolCall(name: "open_app", args: ["name": "微信", "show": "true"])
        _ = try await chain.execute(show)
        _ = try await chain.execute(ToolCall(name: "press_key", args: ["key": "tab"]))
        _ = try await chain.execute(show)
        #expect(log.all == ["run:open_app", asked, "run:press_key", "run:open_app"])
    }

    @Test("带到前面的标记跨链算:干活 Agent、主 Agent 下一轮打字都要问;用户切走后不问")
    func shownAcrossChains() async throws {
        let front = App()
        let shown = ShownMark(recentFront: { front.name == "备忘录" ? 1 : 2 })
        let type = ToolCall(name: "type_text", args: ["text": "x"])
        func run(_ call: ToolCall) async throws -> [String] {
            let log = Log()
            _ = try await chain(log, permissions: PermissionState(), shown: shown).execute(call)
            return log.all
        }
        #expect(try await run(ToolCall(name: "open_app", args: ["name": "备忘录", "show": "true"])) == ["run:open_app"])
        #expect(try await run(type) == [asked, "run:type_text"]) // 换一条链:干活 Agent
        #expect(try await run(type) == [asked, "run:type_text"]) // 主 Agent 下一轮(这里各给一份记忆)
        front.name = "别的"
        #expect(try await run(type) == ["run:type_text"])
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
            ToolCall(name: "press_key", args: ["key": "enter", "ref": "e99"]), // 按键不用 ref,带了也不放过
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
