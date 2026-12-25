import AgentCore
import Foundation
import Testing
@testable import ScreenContext

/// 放行卡与规则 id 用的落点应用名;认不出目标时绝不回落到用户的前台应用
@Suite("落点应用名", .timeLimit(.minutes(1)))
struct LandingNameTests {
    private let user = FrontmostApp(pid: 9, localizedName: nil, bundleID: "com.example.nameless")
    private var target: ActionTarget { ActionTarget(recent: { user }, running: { _ in user }) }

    @Test("没有本地化名时退回 bundleID")
    func bundleIDFallback() {
        #expect(target.landingName == "com.example.nameless")
    }

    private struct Elsewhere: ElementResolving {
        struct Handle: UIElementHandle {
            var summary = "框"
            var isTextInput = true
            var ownerPID: pid_t? { 42 }
            func currentFrame() -> CGRect? { nil }
            func press() -> PressOutcome { .unsupported }
            func focus() -> Bool { false }
        }

        func element(for _: String) -> (any UIElementHandle)? { Handle() }
    }

    @Test("press_key 不用 ref:落点不跟着 ref 的属主走")
    func pressKeyIgnoresRef() {
        let key = ToolCall(name: "press_key", args: ["key": "enter", "ref": "e1"])
        let click = ToolCall(name: "click", args: ["ref": "e1"])
        let other = ActionTarget(recent: { user }, running: { FrontmostApp(pid: $0) })
        #expect(other.resolve(for: key, elements: Elsewhere()).app?.pid == 9)
        #expect(other.resolve(for: click, elements: Elsewhere()).app?.pid == 42)
    }

    @Test("目标未知:解析不出应用,不回落到最近在前台的那个")
    func unknownNeverFallsBack() {
        let task = TaskTarget()
        task.noteUnknown(name: "Ghost")
        TaskTarget.$current.withValue(task) {
            #expect(target.resolve().app == nil)
            #expect(target.bundleID == nil)
        }
    }
}
