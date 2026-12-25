import AgentCore
import CoreGraphics
import Foundation
import ScreenContext
import Testing
@testable import CommonTools
@testable import ComputerUse

/// 假的系统前台:激活成功、或测试里「用户切走了」时改它
final class FakeFront: @unchecked Sendable {
    private let lock = NSLock()
    private var value: pid_t?
    init(_ pid: pid_t?) { value = pid }
    var pid: pid_t? {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
}

/// 后台动作的几道护栏(ADR-0015 第 6 条):不借 open_app 抢前台、不把动作落到用户正在用的应用上
@Suite("后台动作护栏", .timeLimit(.minutes(1)))
struct BackgroundSafetyTests {
    typealias Fakes = ForegroundGuardTests
    typealias Log = ForegroundGuardTests.Log

    private func opener(_ log: Log, idle: Bool, running: TaskTarget.App? = nil) -> OpenAppTool {
        OpenAppTool(readiness: { _, _ in .ready },
                    launch: { _, show in log.add("launch:\(show)"); return .opened(appPath: nil) },
                    runningApp: { _, _ in running }, frontmostApp: { nil },
                    awaitIdleInput: { log.add("idle?"); return idle })
    }

    @Test("open_app show=true:先等用户停手;一直在操作就改为后台打开并说明")
    func showWaitsForIdle() async {
        let quiet = Log()
        let shown = await opener(quiet, idle: true).execute(ToolCall(name: "open_app", args: ["name": "Calculator", "show": "true"]))
        #expect(quiet.all == ["idle?", "launch:true"])
        #expect(shown.detail.contains("已带到前面"))

        let busy = Log()
        let kept = await opener(busy, idle: false).execute(ToolCall(name: "open_app", args: ["name": "Calculator", "show": "true"]))
        #expect(busy.all == ["idle?", "launch:false"])
        #expect(kept.detail.contains("没有带到前面") && kept.detail.contains("还在操作"))

        let back = Log()
        _ = await opener(back, idle: false).execute(ToolCall(name: "open_app", args: ["name": "Calculator"]))
        #expect(back.all == ["launch:false"])
    }

    @Test("后台打开却认不出进程:记成目标未知,不清空;结果说清楚")
    func unrecognizedTarget() async {
        let log = Log()
        let target = TaskTarget()
        target.note(pid: 9, name: "旧目标")
        let result = await TaskTarget.$current.withValue(target) {
            await opener(log, idle: true).execute(ToolCall(name: "open_app", args: ["name": "Ghost"]))
        }
        #expect(target.app == nil)
        #expect(target.unknownName == "Ghost")
        #expect(result.detail.contains("没认出它的进程") && result.detail.contains("list_apps"))
        target.note(pid: 5, name: "认出来了")
        #expect(target.unknownName == nil)
    }

    /// 目标 77;frontmost 依次给出这几个值,最后一个一直沿用
    private func guardian(_ log: Log, fronts: [pid_t]) -> ForegroundGuard {
        let queue = Fronts(fronts)
        let target = ActionTarget(recent: { FrontmostApp(pid: 77, localizedName: "备忘录") },
                                  running: { FrontmostApp(pid: $0, localizedName: "备忘录") })
        return ForegroundGuard(frontmostPID: { queue.next() }, target: target,
                               activate: { pid in log.add("activate:\(pid)"); return true }, pointerOwnerPID: { nil })
    }

    final class Fronts: @unchecked Sendable {
        private let lock = NSLock()
        private var rest: [pid_t]
        init(_ values: [pid_t]) { rest = values }
        func next() -> pid_t { lock.withLock { rest.count > 1 ? rest.removeFirst() : rest[0] } }
    }

    private func type(_ args: [String: String], _ log: Log, _ guardian: ForegroundGuard,
                      handle: Fakes.Handle? = nil) async -> ToolResult {
        await TypeTextTool(typing: Fakes.Typing(log: log), elements: Fakes.Elements(table: handle.map { ["e2": $0] } ?? [:]),
                           poster: Fakes.Poster(log: log), foreground: guardian, frontmostPID: { 77 })
            .execute(ToolCall(name: "type_text", args: args))
    }

    @Test("打字注入之前用户切走了:默认改走后台;要了前台的不打")
    func userSwitchedBeforeTyping() async {
        let quiet = Log()
        _ = await type(["text": "x"], quiet, guardian(quiet, fronts: [77, 99]))
        #expect(quiet.all == ["btype:77:x"])

        let asked = Log()
        let result = await type(["text": "x", "foreground": "true"], asked, guardian(asked, fronts: [99, 99]))
        #expect(result.effect == .refused)
        #expect(result.detail.contains("切走") && result.detail.contains("没有执行"))
        #expect(asked.all == ["activate:77"])
    }

    @Test("打字:ref 不是输入框又移不了焦点:不点,直接拒")
    func nonInputFocus() async {
        let log = Log()
        let handle = Fakes.Handle(log: log, isTextInput: false, focusOK: false, ownerPID: 77)
        let result = await type(["text": "x", "ref": "e2"], log, guardian(log, fronts: [99]), handle: handle)
        #expect(result.effect == .rejected)
        #expect(result.detail.contains("不是输入框"))
        #expect(log.all == ["focus"])
    }

    @Test("后台坐标动作落在目标窗口外:说明可能的原因和怎么办")
    func outsideWindowAdvice() async {
        let log = Log()
        let behind = Fakes().foreground(log: log, front: 99)
        let clicked = await ClickTool(poster: Fakes.Poster(log: log), frontmostPID: { 99 }, pointOwnerPID: { _ in 99 },
                                      screens: { .infinite }, physical: { 0 }, foreground: behind,
                                      windowCovers: { _, _ in false })
            .execute(ToolCall(name: "click", args: ["x": "1", "y": "2"]))
        #expect(clicked.detail.contains("最小化") && clicked.detail.contains("move_cursor=true"))
        let scrolled = await ScrollTool(poster: Fakes.Poster(log: log), screens: { .infinite }, foreground: behind,
                                        windowCovers: { _, _ in false })
            .execute(ToolCall(name: "scroll", args: ["dy": "-3", "x": "1", "y": "2"]))
        #expect(scrolled.detail.contains("最小化") && scrolled.detail.contains("foreground=true"))
        #expect(log.all.isEmpty)
    }
}
