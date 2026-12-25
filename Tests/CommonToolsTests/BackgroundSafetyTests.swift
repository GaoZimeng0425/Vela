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

    private func opener(_ log: Log, idle: Bool, running: TaskTarget.App? = nil, shown: ShownMark = ShownMark(),
                        found: Bool = true) -> OpenAppTool {
        OpenAppTool(readiness: { _, _ in .ready },
                    launch: { _, show in log.add("launch:\(show)"); return found ? .opened(appPath: nil) : .notFound },
                    runningApp: { _, _ in running }, frontmostApp: { nil },
                    awaitIdleInput: { log.add("idle?"); return idle }, shown: shown)
    }

    @Test("open_app:真带到前面且认出进程才记标记;认不出记成未知")
    func marksOnlyWhenActuallyShown() async {
        let notes = TaskTarget.App(pid: 55, name: "备忘录")
        func mark(show: String = "true", idle: Bool = true, running: TaskTarget.App?, found: Bool = true) async -> ShownMark.Value? {
            let shown = ShownMark()
            _ = await opener(Log(), idle: idle, running: running, shown: shown, found: found)
                .execute(ToolCall(name: "open_app", args: ["name": "备忘录", "show": show]))
            return shown.current()
        }
        #expect(await mark(running: notes) == ShownMark.Value(apps: [55: "备忘录"]))
        #expect(await mark(running: nil) == ShownMark.Value(unknown: true))
        #expect(await mark(show: "false", running: notes) == nil)
        #expect(await mark(idle: false, running: notes) == nil)
        #expect(await mark(running: notes, found: false) == nil)
        #expect(await mark(running: TaskTarget.App(pid: Self.own, name: "Vela")) == nil)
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

    static let own = ProcessInfo.processInfo.processIdentifier

    @Test("目标是 Vela 自己:路由与切前台都拒")
    func neverOperatesSelf() async {
        let log = Log()
        let guardian = Fakes().foreground(log: log, front: 99,
                                          target: FrontmostApp(pid: Self.own, localizedName: "Vela"))
        guard case .refused(let refusal) = await guardian.route() else {
            Issue.record("应拒")
            return
        }
        #expect(refusal.detail.contains("不能操作 Vela 自己"))
        #expect(await guardian.prepare()?.detail.contains("不能操作 Vela 自己") == true)
        #expect(await guardian.prepare(owner: Self.own) != nil)
        #expect(log.all.isEmpty)
    }

    @Test("open_app 打开的是 Vela:可以打开,但不记成目标")
    func openingSelfIsNotTarget() async {
        for show in ["true", "false"] {
            let target = TaskTarget()
            let result = await TaskTarget.$current.withValue(target) {
                await opener(Log(), idle: true, running: TaskTarget.App(pid: Self.own, name: "Vela"))
                    .execute(ToolCall(name: "open_app", args: ["name": "Vela", "show": show]))
            }
            #expect(target.app == nil && target.unknownName == "Vela")
            #expect(result.ok && result.detail.contains("不能操作 Vela 自己"))
        }
    }

    @Test("真鼠标:切过去之后落点最上面的窗口不是目标应用的,不点不滚")
    func realMouseNeedsTargetOnTop() async {
        let log = Log()
        let target = ActionTarget(recent: { FrontmostApp(pid: 77, localizedName: "备忘录") },
                                  running: { FrontmostApp(pid: $0, localizedName: "备忘录") })
        let covered = ForegroundGuard(frontmostPID: { 99 }, target: target, activate: { _ in true },
                                      pointerOwnerPID: { nil }, windowOwner: { _ in TopWindow(pid: Self.own) })
        let clicked = await ClickTool(poster: Fakes.Poster(log: log), screens: { .infinite }, physical: { 0 }, foreground: covered)
            .execute(ToolCall(name: "click", args: ["x": "1", "y": "2", "move_cursor": "true"]))
        let scrolled = await ScrollTool(poster: Fakes.Poster(log: log), screens: { .infinite }, foreground: covered)
            .execute(ToolCall(name: "scroll", args: ["dy": "-3", "x": "1", "y": "2", "foreground": "true"]))
        #expect(clicked.effect == .rejected && scrolled.effect == .rejected)
        #expect(log.all.isEmpty)
    }

    @Test("要了前台的打字:聚焦不上要点它时,落点被别的窗口挡着就不点")
    func focusClickNeedsTargetOnTop() async {
        let log = Log()
        let target = ActionTarget(recent: { FrontmostApp(pid: 77, localizedName: "备忘录") },
                                  running: { FrontmostApp(pid: $0, localizedName: "备忘录") })
        let covered = ForegroundGuard(frontmostPID: { 77 }, target: target, activate: { _ in true },
                                      pointerOwnerPID: { nil }, windowOwner: { _ in TopWindow(pid: Self.own) })
        let handle = Fakes.Handle(log: log, isTextInput: true, focusOK: false, ownerPID: 77)
        let result = await type(["text": "x", "ref": "e2", "foreground": "true"], log, covered, handle: handle)
        #expect(result.effect == .rejected)
        #expect(log.all == ["focus"])
    }

    @Test("真鼠标:菜单栏上只点得到目标应用自己的菜单项;Dock 上的拒绝里说用 open_app")
    func menuBarClickable() async {
        // 苹果菜单、应用自己的两项;右边的状态图标不在应用的菜单里
        let frames: [CGRect?] = [CGRect(x: 0, y: 0, width: 30, height: 24),
                                 CGRect(x: 30, y: 0, width: 60, height: 24), nil]
        func click(_ top: TopWindow, x: Int = 40, frames: [CGRect?] = frames,
                   target pid: pid_t? = 77) async -> (ToolResult, [String]) {
            let log = Log()
            let target = ActionTarget(recent: { pid.map { FrontmostApp(pid: $0, localizedName: "备忘录") } },
                                      running: { FrontmostApp(pid: $0, localizedName: "备忘录") })
            let guardian = ForegroundGuard(
                frontmostPID: { 77 }, target: target, activate: { _ in true }, pointerOwnerPID: { nil },
                windowOwner: { _ in top }, ownMenuItem: { $0 == 77 && AppMenuBar.hit($1, frames: frames) })
            let result = await ClickTool(poster: Fakes.Poster(log: log), screens: { .infinite }, physical: { 0 },
                                         foreground: guardian)
                .execute(ToolCall(name: "click", args: ["x": "\(x)", "y": "10", "move_cursor": "true"]))
            return (result, log.all)
        }
        let bar = TopWindow(pid: 1, layer: 24, ownerName: "Window Server")
        let menu = await click(bar)
        #expect(menu.0.ok && menu.1 == ["click:40,10"])
        for refused in [await click(bar, x: 1400), await click(bar, x: 10), await click(bar, frames: []),
                        await click(bar, target: nil)] {
            #expect(refused.0.effect == .rejected && refused.1.isEmpty)
            #expect(refused.0.detail.contains("自己的菜单,没有动鼠标"))
        }
        let dock = await click(TopWindow(pid: 2, layer: 20, ownerName: "Dock"))
        #expect(dock.0.effect == .rejected && dock.0.detail.contains("open_app") && dock.1.isEmpty)
    }

    struct Secure: BackgroundActing {
        let log: Log
        func selectAll(pid _: pid_t) async -> ToolResult? { nil }
        func pressMenuShortcut(_ key: String, pid _: pid_t) async -> ToolResult? { log.add("menu:\(key)"); return nil }
        func scrollBar(pid _: pid_t, at _: CGPoint, dyLines _: Double) async -> ToolResult? { nil }
        func focusedWindowCenter(pid _: pid_t) async -> CGPoint? { nil }
        func focusedIsSecure(pid _: pid_t) async -> Bool { true }
    }

    @Test("后台按键、焦点是密码框:出字符的键与 cmd+v 拒,其余照旧")
    func secureFieldKeys() async {
        let log = Log()
        let tool = PressKeyTool(poster: Fakes.Poster(log: log), foreground: Fakes().foreground(log: log, front: 99),
                                background: Secure(log: log))
        for key in ["a", "7", "space", "shift+a", "alt+e", "cmd+v", "cmd+shift+v"] {
            let result = await tool.execute(ToolCall(name: "press_key", args: ["key": key]))
            #expect(result.effect == .rejected && result.detail.contains("密码框"), "\(key)")
        }
        #expect(log.all.isEmpty)
        for key in ["esc", "tab", "enter", "left"] {
            _ = await tool.execute(ToolCall(name: "press_key", args: ["key": key]))
        }
        #expect(log.all == ["tkey:77:esc", "tkey:77:tab", "tkey:77:enter", "tkey:77:left"])
    }

    @Test("后台打字的结果写明打进了哪个应用")
    func backgroundTypingNamesApp() async {
        let log = Log()
        let result = await type(["text": "x"], log, Fakes().foreground(log: log, front: 99))
        #expect(result.detail.contains("「备忘录」"))
    }

    @Test("look:目标没有在屏窗口退回整屏时说明原因")
    func lookExplainsFullScreen() async {
        let log = Log()
        let result = await LookTool(vision: Seeing(), screenshot: { nil },
                                    appScreenshot: { _ in AppScreenshot(jpeg: Data([1]), appOnly: false) },
                                    foreground: Fakes().foreground(log: log, front: 99))
            .execute(ToolCall(name: "look", args: ["question": "q"]))
        #expect(result.detail.contains("目标应用在主屏上没有窗口,这是整屏"))
    }

    private struct Seeing: LanguageModel {
        func stream(_: ModelRequest) -> AsyncThrowingStream<ModelEvent, Error> {
            AsyncThrowingStream { continuation in
                continuation.yield(.done(AssistantMessage(text: "看到了")))
                continuation.finish()
            }
        }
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

    @Test("scroll 不给位置:鼠标下是用户切去的别的应用(不是落点应用)就不滚;在目标窗口上照滚")
    func scrollWithoutPositionNeedsTargetUnderPointer() async {
        let target = TaskTarget()
        target.note(pid: 66, name: "Pages")
        let overSlack = Log()
        let refused = await TaskTarget.$current.withValue(target) {
            await ScrollTool(poster: Fakes.Poster(log: overSlack), screens: { .infinite },
                             foreground: Fakes().foreground(log: overSlack, front: 66, pointerOwner: 99))
                .execute(ToolCall(name: "scroll", args: ["foreground": "true", "dy": "-3"]))
        }
        #expect(refused.effect == .refused)
        #expect(refused.detail == "鼠标下不是要操作的应用的窗口,这一步没有执行——传 ref 或坐标 x/y 指定在哪里滚")
        #expect(overSlack.all.isEmpty)

        let overPages = Log()
        let scrolled = await TaskTarget.$current.withValue(target) {
            await ScrollTool(poster: Fakes.Poster(log: overPages), screens: { .infinite },
                             foreground: Fakes().foreground(log: overPages, front: 66, pointerOwner: 66))
                .execute(ToolCall(name: "scroll", args: ["foreground": "true", "dy": "-3"]))
        }
        #expect(scrolled.ok)
        #expect(overPages.all == ["scroll:-3"])
    }

    @Test("还要等多久:按住左键一律再等;否则不足静止间隔睡到够,够了不等")
    func inputWaitRule() {
        #expect(ForegroundGuard.inputWait(idle: 30, leftButtonHeld: true) == .milliseconds(100))
        #expect(ForegroundGuard.inputWait(idle: 0.5, leftButtonHeld: false) == .milliseconds(510))
        #expect(ForegroundGuard.inputWait(idle: 1, leftButtonHeld: false) == nil)
    }
}
