import AgentCore
import Foundation
import ProcessRunner
import ScreenContext
import ShortcutsBridge
import Testing
@testable import CommonTools
@testable import ComputerUse

/// 动作工具的效果分档接线(票 A-1):只断言 ToolResult.effect;
/// ok 与 detail 的行为由既有测试钉住,这里不重复。
@Suite("动作效果接线", .timeLimit(.minutes(1)))
struct ActionEffectToolTests {
    // MARK: - 假件

    final class StubCatalog: AppCataloging, @unchecked Sendable {
        var running: [RunningApp] = []
        var quitResult: QuitOutcome = .quit
        func installedApps() async -> [InstalledApp] { [] }
        func runningApps() async -> [RunningApp] { running }
        func quit(_ app: RunningApp) async -> QuitOutcome { quitResult }
    }

    struct StubPoster: EventSynthesizing {
        var canPost = true
        var chordOK = true
        var canPostEvents: Bool { canPost }
        func pressKeyChord(_ key: String) async -> Bool { chordOK }
        func click(x: Double, y: Double, button: String, clickCount: Int) async -> Bool { true }
        func moveMouse(x: Double, y: Double) async -> Bool { true }
        func scroll(dyLines: Double) async -> Bool { true }
    }

    final class StubRunner: ScriptRunning, @unchecked Sendable {
        var result = ScriptResult(exitCode: 0, output: "")
        var error: (any Error)?
        func run(command: String, timeout: Duration) async throws -> ScriptResult {
            if let error { throw error }
            return result
        }
    }

    private static func app(_ name: String) -> RunningApp {
        RunningApp(pid: 1, name: name, aliases: [name.lowercased()], isActive: false)
    }

    // MARK: - quit_app

    @Test("quit_app:quit=confirmed(轮询核实)pending=delivered notSent=rejected")
    func quitEffects() async {
        for (outcome, effect) in [(QuitOutcome.quit, ActionEffect.confirmed), (.pending, .delivered), (.notSent, .rejected)] {
            let catalog = StubCatalog()
            catalog.running = [Self.app("备忘录")]
            catalog.quitResult = outcome
            let result = await QuitAppTool(catalog: catalog).execute(
                ToolCall(name: "quit_app", args: ["name": "备忘录"]))
            #expect(result.effect == effect, "\(outcome) 应映射 \(effect),实际 \(String(describing: result.effect))")
        }
    }

    // MARK: - press_key / type_text(键盘兜底)

    @Test("press_key 与键盘兜底打字:CGEvent 无回执 → delivered")
    func syntheticPathsDelivered() async {
        let poster = StubPoster()
        let key = await PressKeyTool(poster: poster).execute(ToolCall(name: "press_key", args: ["key": "enter"]))
        #expect(key.effect == .delivered)

        let typing = await RealKeyboardTyping(poster: poster).type("你好")
        #expect(typing.effect == .delivered)
    }

    final class StubShortcutRunner: ShortcutsRunning, @unchecked Sendable {
        var output = ""
        var error: (any Error)?
        func listNames() async throws -> [String] { [] }
        func run(name: String, input: String?) async throws -> String {
            if let error { throw error }
            return output
        }
    }

    @Test("run_shortcut:跑完=confirmed;超时/运行失败=uncertain(已投递可能部分执行,禁盲重试);打断=uncertain")
    func runShortcutEffects() async {
        let runner = StubShortcutRunner()
        let tool = RunShortcutTool(runner: runner)
        let call = ToolCall(name: "run_shortcut", args: ["name": "整理桌面"])

        runner.error = nil
        #expect(await tool.execute(call).effect == .confirmed)

        runner.error = ShortcutsError.timedOut(name: "整理桌面")
        #expect(await tool.execute(call).effect == .uncertain)

        // runFailed 混装「启动失败」与「退出码非 0」:保守 uncertain(评审 P1-1)
        runner.error = ShortcutsError.runFailed(name: "整理桌面", reason: "exit 1")
        #expect(await tool.execute(call).effect == .uncertain)

        runner.error = CancellationError()
        #expect(await tool.execute(call).effect == .uncertain)
    }

    // MARK: - run_script

    @Test("run_script:跑完=confirmed(退出码即证据);超时/打断=uncertain;启动失败=rejected")
    func runScriptEffects() async {
        let runner = StubRunner()
        let tool = RunScriptTool(runner: runner)
        let call = ToolCall(name: "run_script", args: ["command": "ls"])

        runner.error = nil
        #expect(await tool.execute(call).effect == .confirmed)

        runner.error = ProcessRunError.timedOut
        #expect(await tool.execute(call).effect == .uncertain)

        runner.error = CancellationError()
        #expect(await tool.execute(call).effect == .uncertain)

        runner.error = ProcessRunError.launchFailed("no shell")
        #expect(await tool.execute(call).effect == .rejected)
    }

    // MARK: - click 语义通道(P2-5:最微妙的 ok=true+uncertain 组合补断言)

    struct StubHandle: UIElementHandle {
        var pressOutcome: PressOutcome
        var summary: String { "button「测试」" }
        var isTextInput: Bool { false }
        func currentFrame() -> CGRect? { CGRect(x: 10, y: 10, width: 20, height: 20) }
        func press() -> PressOutcome { pressOutcome }
        func focus() -> Bool { false }
    }

    struct StubElements: ElementResolving {
        var handle: (any UIElementHandle)?
        func element(for ref: String) -> (any UIElementHandle)? { handle }
    }

    /// 应用级的指向(ADR-0050 选择器):ref 表里有,但点了没用
    private struct AppRefHandle: UIElementHandle {
        var summary: String { "「Safari」" }
        var isTextInput: Bool { false }
        var role: String { "AXApplication" }
        var label: String { "Safari" }
        func currentFrame() -> CGRect? { CGRect(x: 0, y: 0, width: 100, height: 100) }
        func press() -> PressOutcome { .pressed }
        func focus() -> Bool { false }
    }

    @Test("应用级的指向不能点(ADR-0050):明确报用 open_app,不退到点屏幕中央")
    func appRefRefused() async {
        var elements = StubElements()
        elements.handle = AppRefHandle()
        let result = await ClickTool(poster: StubPoster(), elements: elements).execute(
            ToolCall(name: "click", args: ["ref": "e1"]))
        #expect(result.effect == .rejected && !result.ok)
        #expect(result.detail.contains("open_app") && result.detail.contains("应用级"))
    }

    @Test("click ref 语义通道:pressed→delivered;uncertain→uncertain 且 ok=true(照旧报成功防误重试)")
    func clickSemanticEffects() async {
        let poster = StubPoster()
        let call = ToolCall(name: "click", args: ["ref": "e1"])

        var elements = StubElements()
        elements.handle = StubHandle(pressOutcome: .pressed)
        let pressed = await ClickTool(poster: poster, elements: elements).execute(call)
        #expect(pressed.effect == .delivered && pressed.ok)

        elements.handle = StubHandle(pressOutcome: .uncertain)
        let uncertain = await ClickTool(poster: poster, elements: elements).execute(call)
        #expect(uncertain.effect == .uncertain && uncertain.ok)
    }

    // MARK: - 失败出口(票 A-2:P2-2 补 rejected)

    @Test("ref 失效(快照已换代)→ rejected:换法重试安全")
    func staleRefIsRejected() async {
        let poster = StubPoster()
        let empty = StubElements() // 表里没有 e1 → staleRef
        let result = await ClickTool(poster: poster, elements: empty).execute(
            ToolCall(name: "click", args: ["ref": "e1"]))
        #expect(result.effect == .rejected && !result.ok)
    }

    @Test("press_key 序列中途失败 → uncertain(修饰键可能已按下,禁盲重试)")
    func pressKeyMidSequenceFailureUncertain() async {
        var poster = StubPoster()
        poster.chordOK = false
        let result = await PressKeyTool(poster: poster).execute(
            ToolCall(name: "press_key", args: ["key": "cmd+c"]))
        #expect(result.effect == .uncertain && !result.ok)
    }

    @Test("无权限 → rejected(前置判定,未投递)")
    func noPermissionRejected() async {
        var poster = StubPoster()
        poster.canPost = false
        let result = await PressKeyTool(poster: poster).execute(
            ToolCall(name: "press_key", args: ["key": "enter"]))
        #expect(result.effect == .rejected && !result.ok)
    }

    @Test("quit_app 名字解析失败(没在运行/多个匹配)→ rejected,可换法")
    func quitMatchFailuresRejected() async {
        let catalog = StubCatalog()
        catalog.running = [] // 没在运行
        var result = await QuitAppTool(catalog: catalog).execute(
            ToolCall(name: "quit_app", args: ["name": "微信"]))
        #expect(result.effect == .rejected && !result.ok)

        catalog.running = [ // 两个不同 app 都叫得上来 → 多匹配
            RunningApp(pid: 1, name: "微信", aliases: ["chat"], isActive: false),
            RunningApp(pid: 2, name: "ChatApp", aliases: ["chat"], isActive: false),
        ]
        result = await QuitAppTool(catalog: catalog).execute(
            ToolCall(name: "quit_app", args: ["name": "chat"]))
        #expect(result.effect == .rejected && !result.ok)
    }
}
