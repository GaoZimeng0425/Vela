import AgentCore
import Foundation
import Testing
@testable import ScreenContext

/// 高危认的是真正会按到的控件:坐标查接到点击的那个应用,回车查默认按钮,空格查焦点控件
@Suite("门控要看的控件从哪来", .timeLimit(.minutes(1)))
struct GateControlTargetTests {
    /// 按进程给控件,记下查了谁
    final class Elements: ElementResolving, @unchecked Sendable {
        private let lock = NSLock()
        private var log: [String] = []
        var queries: [String] { lock.withLock { log } }
        var atPoint: [pid_t: GateControl] = [:]
        var focused: GateControl?
        var defaultOne: GateControl?

        func element(for _: String) -> (any UIElementHandle)? { nil }

        func controls(at _: CGPoint, in pid: pid_t) -> [GateControl] {
            lock.withLock { log.append("point:\(pid)") }
            return atPoint[pid].map { [$0] } ?? []
        }

        func focusedControl(in pid: pid_t) -> GateControl? {
            lock.withLock { log.append("focused:\(pid)") }
            return focused
        }

        func defaultButton(in pid: pid_t) -> GateControl? {
            lock.withLock { log.append("default:\(pid)") }
            return defaultOne
        }
    }

    final class Tools: ToolExecuting, @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String] = []
        let specs: [ToolSpec] = []
        var ran: [String] { lock.withLock { items } }
        func execute(_ call: ToolCall) async -> ToolResult {
            lock.withLock { items.append(call.name) }
            return .success("ok")
        }
    }

    final class Deny: Approving, @unchecked Sendable {
        private let lock = NSLock()
        private var items: [ApprovalRequest] = []
        var asked: [ApprovalRequest] { lock.withLock { items } }
        func approve(_ request: ApprovalRequest) async -> Approval {
            lock.withLock { items.append(request) }
            return .denied
        }
    }

    private let targetPID: pid_t = 101
    private let wechatPID: pid_t = 202
    /// 屏幕外的点:查不到窗口属主,点击落到前台应用
    private let nowhere = ["x": "-100000", "y": "-100000"]

    private func button(_ label: String, bundleID: String, app: String) -> GateControl {
        GateControl(role: "AXButton", label: label, pressable: true, bundleID: bundleID, appName: app)
    }

    /// 任务目标是备忘录,前台是微信
    private func run(_ call: ToolCall, _ elements: Elements, front: pid_t? = nil) async throws -> (asked: [ApprovalRequest], ran: [String]) {
        let wechat = FrontmostApp(pid: wechatPID, localizedName: "微信", bundleID: "com.tencent.xinWeChat")
        let notes = FrontmostApp(pid: targetPID, localizedName: "备忘录", bundleID: "com.apple.Notes")
        let target = ActionTarget(recent: { wechat }, running: { _ in notes }, front: { [front] in front ?? 202 })
        let tools = Tools()
        let approver = Deny()
        let gate = GatedExecutor(
            inner: tools, chain: GateChain(rules: [DangerRule()]), approver: approver,
            scene: { call in
                GateScene(bundleID: target.bundleID, appName: target.landingName,
                          controls: { target.controls(for: call, elements: elements) })
            })
        let task = TaskTarget()
        task.note(pid: targetPID, name: "备忘录")
        try await TaskTarget.$current.withValue(task) {
            do { _ = try await gate.execute(call) } catch is GateDenied {}
        }
        return (approver.asked, tools.ran)
    }

    @Test("目标是备忘录、它就在前台,这一下落在盖住它的微信「发送」上:会问,卡上写微信")
    func clickLandsOnAnotherApp() async throws {
        let elements = Elements()
        elements.atPoint[targetPID] = button("发送", bundleID: "com.tencent.xinWeChat", app: "微信")
        let result = try await run(ToolCall(name: "click", args: nowhere), elements, front: targetPID)
        #expect(elements.queries == ["point:101"])
        let card = try #require(result.asked.first)
        #expect(card.reason.contains("微信") && card.reason.contains("发送") && !card.reason.contains("备忘录"))
        #expect(card.conversationScope == "在「微信」里发消息")
        #expect(result.ran.isEmpty)
    }

    @Test("后台点击发给目标应用:查目标那个,不查盖在上面的")
    func backgroundClickAsksTarget() async throws {
        let elements = Elements()
        elements.atPoint[wechatPID] = button("发送", bundleID: "com.tencent.xinWeChat", app: "微信")
        let result = try await run(ToolCall(name: "click", args: nowhere), elements)
        #expect(elements.queries == ["point:101"])
        #expect(result.asked.isEmpty && result.ran == ["click"])
    }

    @Test("回车查默认按钮与焦点控件,空格查焦点控件", arguments: [
        ("enter", false, ["default:101", "focused:101"]), ("cmd+enter", true, ["default:101", "focused:101"]),
        ("enter", true, ["default:101", "focused:101"]), ("space", true, ["focused:101"]),
    ])
    func keysAskTheRightControl(key: String, onFocus: Bool, queries: [String]) async throws {
        let elements = Elements()
        let delete = button("删除", bundleID: "com.apple.Notes", app: "备忘录")
        // 网页、Electron 弹窗没有默认按钮,只有焦点
        if onFocus { elements.focused = delete } else { elements.defaultOne = delete }
        let result = try await run(ToolCall(name: "press_key", args: ["key": key]), elements)
        #expect(elements.queries == queries)
        #expect(result.asked.first?.reason.contains("删除") == true && result.ran.isEmpty)
    }

    @Test("带 ref:活的读不到名字时用快照里记下的角色与名字")
    func snapshotFallback() {
        let empty = GateControl(role: "AXButton", label: "", pressable: true, bundleID: "a", appName: "甲")
        let parent = GateControl(role: "AXGroup", label: "工具栏")
        for live in [[], [empty, parent]] {
            let controls = AXSnapshotter.filled(live, role: "AXButton", label: "发送")
            #expect(controls.first?.label == "发送" && controls.first?.role == "AXButton")
            #expect(controls.count == max(live.count, 1))
        }
        let named = GateControl(role: "AXButton", label: "取消")
        #expect(AXSnapshotter.filled([named], role: "AXButton", label: "发送") == [named])
    }

    @Test("默认按钮不危险就不问;别的键不读控件")
    func harmlessKeys() async throws {
        let elements = Elements()
        elements.defaultOne = button("好", bundleID: "com.apple.Notes", app: "备忘录")
        #expect(try await run(ToolCall(name: "press_key", args: ["key": "enter"]), elements).asked.isEmpty)
        #expect(try await run(ToolCall(name: "press_key", args: ["key": "tab"]), elements).ran == ["press_key"])
        #expect(elements.queries == ["default:101", "focused:101"])
    }
}
