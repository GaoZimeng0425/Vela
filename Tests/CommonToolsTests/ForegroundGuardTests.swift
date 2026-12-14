import CoreGraphics
import Foundation
import Testing
import AgentCore
import ScreenContext
@testable import ComputerUse
@testable import CommonTools

/// 前台守卫(ADR-0021 第 4 条 2026-12-14 改正):对话窗口发送后留在前面,
/// 发往前台的动作与截屏之前,前台是 Vela 就先把目标应用切过来;切不过去这一步不执行。
/// 激活与前台判断全经注入的假件,顺序由同一条日志证明(不等时间)。
@Suite("前台守卫")
struct ForegroundGuardTests {
    // MARK: - 假件

    final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String] = []
        func add(_ s: String) { lock.withLock { items.append(s) } }
        var all: [String] { lock.withLock { items } }
    }

    struct Poster: EventSynthesizing {
        let log: Log
        var canPostEvents: Bool { true }
        var secureInputActive: Bool { false }
        func pressKeyChord(_ key: String) async -> Bool { log.add("key:\(key)"); return true }
        func click(x: Double, y: Double, button: String, clickCount: Int) async -> Bool {
            log.add("click:\(Int(x)),\(Int(y))"); return true
        }
        func moveMouse(x: Double, y: Double) async -> Bool { log.add("move:\(Int(x)),\(Int(y))"); return true }
        func scroll(dyLines: Double) async -> Bool { log.add("scroll:\(Int(dyLines))"); return true }
        func targetedClick(pid: pid_t, x: Double, y: Double, button: String, clickCount: Int) async -> Bool {
            log.add("targeted:\(pid)@\(Int(x)),\(Int(y))"); return true
        }
    }

    struct Typing: TextTyping {
        let log: Log
        func type(_ text: String) async -> ToolResult { log.add("type:\(text)"); return .success("ok") }
    }

    struct Handle: UIElementHandle {
        let log: Log
        var summary = "button「发送」"
        var isTextInput = false
        var pressOutcome = PressOutcome.unsupported
        var ownerPID: pid_t?
        func currentFrame() -> CGRect? { CGRect(x: 100, y: 200, width: 40, height: 20) }
        func press() -> PressOutcome { log.add("press"); return pressOutcome }
        func focus() -> Bool { log.add("focus"); return true }
    }

    struct Elements: ElementResolving {
        let table: [String: Handle]
        func element(for ref: String) -> (any UIElementHandle)? { table[ref] }
    }

    final class Vision: LanguageModel, @unchecked Sendable {
        func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, Error> {
            AsyncThrowingStream { continuation in
                continuation.yield(.done(AssistantMessage(text: "看到了")))
                continuation.finish()
            }
        }
    }

    /// 前台是 Vela 与否、最近在用的应用、激活成败都由参数定;激活写进同一条日志
    private func foreground(log: Log, selfFront: Bool = true,
                            target: FrontmostApp? = FrontmostApp(pid: 77, localizedName: "备忘录"),
                            activates: Bool = true) -> ForegroundGuard {
        ForegroundGuard(selfIsFrontmost: { selfFront }, target: { target },
                        activate: { pid in log.add("activate:\(pid)"); return activates })
    }

    private func click(_ log: Log, _ guardian: ForegroundGuard, elements: [String: Handle] = [:]) -> ClickTool {
        ClickTool(poster: Poster(log: log), elements: Elements(table: elements), frontmostPID: { 77 },
                  pointOwnerPID: { _ in nil }, screens: { .infinite }, physical: { 0 }, foreground: guardian)
    }

    // MARK: - 前台是 Vela:先切再动手

    @Test("press_key:先激活最近在用的应用,再按键")
    func pressKeyActivatesFirst() async {
        let log = Log()
        let result = await PressKeyTool(poster: Poster(log: log), foreground: foreground(log: log))
            .execute(ToolCall(name: "press_key", args: ["key": "cmd+a"]))
        #expect(result.ok)
        #expect(log.all == ["activate:77", "key:cmd+a"])
    }

    @Test("type_text 不带 ref:先激活再打字")
    func typeWithoutRefActivatesFirst() async {
        let log = Log()
        let result = await TypeTextTool(typing: Typing(log: log), poster: Poster(log: log), foreground: foreground(log: log))
            .execute(ToolCall(name: "type_text", args: ["text": "你好"]))
        #expect(result.ok)
        #expect(log.all == ["activate:77", "type:你好"])
    }

    @Test("click 坐标:先激活再 hit-test / 投递")
    func coordinateClickActivatesFirst() async {
        let log = Log()
        let result = await click(log, foreground(log: log)).execute(ToolCall(name: "click", args: ["x": "100", "y": "200"]))
        #expect(result.ok)
        #expect(log.all == ["activate:77", "targeted:77@100,200"])
    }

    @Test("click ref:语义通道按得下就不切前台;落到坐标点击时先切到元素属主")
    func refClickActivatesOwnerOnlyForCoordinates() async {
        let pressed = Log()
        let byPress = await click(pressed, foreground(log: pressed),
                                  elements: ["e1": Handle(log: pressed, pressOutcome: .pressed, ownerPID: 88)])
            .execute(ToolCall(name: "click", args: ["ref": "e1"]))
        #expect(byPress.ok)
        #expect(pressed.all == ["press"])

        let fallback = Log()
        let byPoint = await click(fallback, foreground(log: fallback),
                                  elements: ["e1": Handle(log: fallback, ownerPID: 88)])
            .execute(ToolCall(name: "click", args: ["ref": "e1"]))
        #expect(byPoint.ok)
        #expect(fallback.all == ["press", "activate:88", "targeted:77@120,210"])
    }

    @Test("scroll:先激活再移鼠标、滚动")
    func scrollActivatesFirst() async {
        let log = Log()
        let result = await ScrollTool(poster: Poster(log: log), screens: { .infinite }, foreground: foreground(log: log))
            .execute(ToolCall(name: "scroll", args: ["dy": "-3", "x": "10", "y": "20"]))
        #expect(result.ok)
        #expect(log.all == ["activate:77", "move:10,20", "scroll:-3"])
    }

    @Test("look:先激活再截屏(免得截到对话窗口)")
    func lookActivatesBeforeScreenshot() async {
        let log = Log()
        let look = LookTool(vision: Vision(), screenshot: { log.add("screenshot"); return Data([1]) },
                            foreground: foreground(log: log))
        let result = await look.execute(ToolCall(name: "look", args: ["question": "屏幕上有什么"]))
        #expect(result.ok)
        #expect(log.all == ["activate:77", "screenshot"])
    }

    // MARK: - 切不过去:这一步不执行

    @Test("取不到要操作的应用:工具失败、提示先 open_app,按键没发")
    func noTargetRefuses() async {
        let log = Log()
        let result = await PressKeyTool(poster: Poster(log: log), foreground: foreground(log: log, target: nil))
            .execute(ToolCall(name: "press_key", args: ["key": "enter"]))
        #expect(!result.ok)
        #expect(result.effect == .rejected)
        #expect(result.detail == "前台是 Vela 的对话窗口,不知道要操作哪个应用,这一步没有执行——先用 open_app 打开要操作的应用")
        #expect(log.all.isEmpty)
    }

    @Test("激活等不到:工具失败、说出应用名,字没打")
    func activationTimeoutRefuses() async {
        let log = Log()
        let result = await TypeTextTool(typing: Typing(log: log), poster: Poster(log: log),
                                        foreground: foreground(log: log, activates: false))
            .execute(ToolCall(name: "type_text", args: ["text": "x"]))
        #expect(!result.ok)
        #expect(result.detail == "没能把「备忘录」切到前台(前台仍是 Vela 的对话窗口),这一步没有执行——可以先用 open_app 打开它再试")
        #expect(log.all == ["activate:77"])
    }

    // MARK: - 前台不是 Vela:不动(语音路径、open_app 之后)

    @Test("前台本来就不是 Vela:不激活,照常动手")
    func notSelfFrontmostIsNoOp() async {
        let log = Log()
        let guardian = foreground(log: log, selfFront: false)
        _ = await PressKeyTool(poster: Poster(log: log), foreground: guardian)
            .execute(ToolCall(name: "press_key", args: ["key": "enter"]))
        _ = await TypeTextTool(typing: Typing(log: log), poster: Poster(log: log), foreground: guardian)
            .execute(ToolCall(name: "type_text", args: ["text": "x"]))
        #expect(log.all == ["key:enter", "type:x"])
    }
}
