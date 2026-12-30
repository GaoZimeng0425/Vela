import AgentCore
import CoreGraphics
import Foundation
import ScreenContext
import Testing
@testable import CommonTools
@testable import ComputerUse

/// 电脑操作默认在后台(ADR-0015 第 6 条):目标不在前台时,每个动作都不激活应用、不动真鼠标;
/// 后台做不成就报没执行,并说出怎么要前台。假件与前台守卫的测试共用,顺序看同一条日志。
@Suite("后台动作", .timeLimit(.minutes(5)))
struct BackgroundActionTests {
    typealias Fakes = ForegroundGuardTests
    typealias Log = ForegroundGuardTests.Log

    struct Actions: BackgroundActing {
        let log: Log
        var selects = true
        var menu = true
        var bar = false
        func selectAll(pid: pid_t) async -> ToolResult? { log.add("selectAll:\(pid)"); return selects ? .success("全选") : nil }
        func pressMenuShortcut(_ key: String, pid: pid_t) async -> ToolResult? {
            log.add("menu:\(pid):\(key)"); return menu ? .success("菜单") : nil
        }

        func scrollBar(pid: pid_t, at point: CGPoint, dyLines: Double) async -> ToolResult? {
            log.add("bar:\(pid)@\(Int(point.x)),\(Int(point.y))"); return bar ? .success("滚动条") : nil
        }

        func focusedWindowCenter(pid: pid_t) async -> CGPoint? { CGPoint(x: 500, y: 400) }
    }

    /// 目标是 77,前台是别的应用 99
    private func behind(_ log: Log) -> ForegroundGuard {
        Fakes().foreground(log: log, front: 99)
    }

    private func press(_ key: String, _ log: Log, _ actions: Actions, poster: Fakes.Poster? = nil) async -> ToolResult {
        await PressKeyTool(poster: poster ?? Fakes.Poster(log: log), foreground: behind(log), background: actions)
            .execute(ToolCall(name: "press_key", args: ["key": key]))
    }

    private func scroll(_ args: [String: String], _ log: Log, bar: Bool = false, covers: Bool = true,
                        targeted: Bool = true) async -> ToolResult {
        var poster = Fakes.Poster(log: log)
        poster.targetedOK = targeted
        return await ScrollTool(poster: poster, screens: { .infinite }, foreground: behind(log),
                                background: Actions(log: log, bar: bar), windowCovers: { _, _ in covers })
            .execute(ToolCall(name: "scroll", args: args))
    }

    @Test("打字:直接送给后台应用;带 ref 先 AX 聚焦")
    func typesInBackground() async {
        let log = Log()
        let tool = TypeTextTool(typing: Fakes.Typing(log: log),
                                elements: Fakes.Elements(table: ["e2": Fakes.Handle(log: log, isTextInput: true, ownerPID: 77)]),
                                poster: Fakes.Poster(log: log), foreground: behind(log))
        _ = await tool.execute(ToolCall(name: "type_text", args: ["text": "你好"]))
        _ = await tool.execute(ToolCall(name: "type_text", args: ["text": "再见", "ref": "e2"]))
        #expect(log.all == ["btype:77:你好", "focus", "btype:77:再见"])
    }

    @Test("打字:焦点移不过去就定向点一下再核对,仍不行报没执行,不打字、不动真鼠标")
    func typeFocusFailure() async {
        let log = Log()
        let handle = Fakes.Handle(log: log, isTextInput: true, focusOK: false, ownerPID: 77)
        let result = await TypeTextTool(typing: Fakes.Typing(log: log), elements: Fakes.Elements(table: ["e2": handle]),
                                        poster: Fakes.Poster(log: log), foreground: behind(log))
            .execute(ToolCall(name: "type_text", args: ["text": "x", "ref": "e2"]))
        #expect(result.effect == .rejected)
        #expect(result.detail.contains("foreground=true"))
        #expect(log.all == ["focus", "targeted:77@120,210", "focus"])
    }

    @Test("按键:全选设选区;带 ⌘ 的按菜单项;其余定向发给应用")
    func keysInBackground() async {
        let log = Log()
        _ = await press("cmd+a", log, Actions(log: log))
        _ = await press("cmd+c", log, Actions(log: log))
        let plain = await press("enter", log, Actions(log: log))
        #expect(log.all == ["selectAll:77", "menu:77:cmd+c", "tkey:77:enter"])
        #expect(plain.effect == .delivered)
        #expect(plain.detail.contains("没有回执"))
    }

    @Test("按键:全选与菜单都走不通时落到定向按键;定向也发不了报没执行")
    func keyFallbacks() async {
        let log = Log()
        _ = await press("cmd+a", log, Actions(log: log, selects: false, menu: false))
        #expect(log.all == ["selectAll:77", "menu:77:cmd+a", "tkey:77:cmd+a"])

        let failed = Log()
        var poster = Fakes.Poster(log: failed)
        poster.targetedOK = false
        let result = await press("enter", failed, Actions(log: failed), poster: poster)
        #expect(result.effect == .rejected)
        #expect(result.detail.contains("foreground=true"))
        #expect(failed.all == ["tkey:77:enter"])
    }

    @Test("滚动:先滚动条,不行定向滚轮;没给位置用目标应用焦点窗口的中心")
    func scrollsInBackground() async {
        let byBar = Log()
        _ = await scroll(["dy": "-3"], byBar, bar: true)
        #expect(byBar.all == ["bar:77@500,400"])

        let byWheel = Log()
        _ = await scroll(["dy": "-3", "x": "10", "y": "20"], byWheel)
        #expect(byWheel.all == ["bar:77@10,20", "tscroll:77@10,20:-3"])
    }

    @Test("滚动:落点不在目标应用窗口里、或后台发不了:报没执行,没有任何全局事件")
    func scrollRefusals() async {
        let outside = Log()
        let notCovered = await scroll(["dy": "-3", "x": "10", "y": "20"], outside, covers: false)
        #expect(notCovered.effect == .rejected)
        #expect(outside.all.isEmpty)

        let failed = Log()
        let result = await scroll(["dy": "-3"], failed, targeted: false)
        #expect(result.effect == .rejected)
        #expect(result.detail.contains("foreground=true"))
        #expect(failed.all == ["bar:77@500,400", "tscroll:77@500,400:-3"])
    }

    @Test("坐标点击:落点要在目标应用窗口里;定向失败不补真鼠标")
    func clickRefusals() async {
        func click(_ log: Log, covers: Bool, targeted: Bool) async -> ToolResult {
            var poster = Fakes.Poster(log: log)
            poster.targetedOK = targeted
            return await ClickTool(poster: poster, frontmostPID: { 99 }, pointOwnerPID: { _ in 99 }, screens: { .infinite },
                                   physical: { 0 }, foreground: behind(log), windowCovers: { _, _ in covers })
                .execute(ToolCall(name: "click", args: ["x": "1", "y": "2"]))
        }
        let outside = Log()
        #expect(await click(outside, covers: false, targeted: true).effect == .rejected)
        #expect(outside.all.isEmpty)

        let failed = Log()
        let result = await click(failed, covers: true, targeted: false)
        #expect(result.detail.contains("move_cursor"))
        #expect(failed.all == ["targeted:77@1,2"])
    }

    @Test("open_app:默认后台打开且不认新前台当目标;show=true 带到前面")
    func openAppBackgroundByDefault() async {
        let log = Log()
        let target = TaskTarget()
        let tool = OpenAppTool(readiness: { _, _ in .ready },
                               launch: { _, show in log.add("launch:\(show)"); return .opened(appPath: nil) },
                               runningApp: { _, _ in nil },
                               frontmostApp: { log.add("front?"); return TaskTarget.App(pid: 9, name: "用户在用的") },
                               awaitIdleInput: { true })
        let quiet = await TaskTarget.$current.withValue(target) {
            await tool.execute(ToolCall(name: "open_app", args: ["name": "Calculator"]))
        }
        #expect(log.all == ["launch:false"])
        #expect(target.app == nil && target.unknownName == "Calculator")
        #expect(quiet.detail.contains("没认出它的进程"))

        let shown = await tool.execute(ToolCall(name: "open_app", args: ["name": "Calculator", "show": "true"]))
        #expect(shown.detail.contains("已带到前面"))
        #expect(OpenAppTool.openArguments(["-a", "x"], show: false) == ["-g", "-a", "x"])
        #expect(OpenAppTool.openArguments(["-a", "x"], show: true) == ["-a", "x"])
        #expect(tool.parameters.first { $0.name == "show" }?.required == true)
    }

    private struct Seeing: LanguageModel {
        func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, Error> {
            AsyncThrowingStream { continuation in
                continuation.yield(.done(AssistantMessage(text: "看到了")))
                continuation.finish()
            }
        }
    }

    @Test("look:目标在后台只截它的窗口并注明;在前台照旧整屏;都不切前台")
    func lookCapturesBackgroundApp() async {
        let log = Log()
        func look(_ guardian: ForegroundGuard) async -> ToolResult {
            await LookTool(vision: Seeing(), screenshot: { log.add("full"); return Data([1]) },
                           appScreenshot: { pid in log.add("app:\(pid)"); return AppScreenshot(jpeg: Data([2]), appOnly: true) },
                           foreground: guardian)
                .execute(ToolCall(name: "look", args: ["question": "q"]))
        }
        let back = await look(behind(log))
        #expect(back.image == Data([2]))
        #expect(back.detail.contains("自己的窗口"))
        let front = await look(Fakes().foreground(log: log, front: 77))
        #expect(front.image == Data([1]))
        #expect(log.all == ["app:77", "full"])
    }
}
