import AgentCore
import CoreGraphics
import Foundation
import ScreenContext
import ShortcutsBridge
import Testing
@testable import CommonTools
@testable import ComputerUse

/// 前台守卫(ADR-0021 第 4 条 2026-12-14 改正):对话窗口发送后留在前面,
/// 发往前台的动作与截屏之前,前台是 Vela 就先把目标应用切过来;切不过去这一步不执行。
/// 激活与前台判断全经注入的假件,顺序由同一条日志证明(不等时间)。
@Suite("前台守卫", .timeLimit(.minutes(1)))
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
        var canPostEvents = true
        var secureInputActive: Bool { false }
        func pressKeyChord(_ key: String) async -> Bool { log.add("key:\(key)"); return true }
        func click(x: Double, y: Double, button: String, clickCount: Int) async -> Bool {
            log.add("click:\(Int(x)),\(Int(y))"); return true
        }

        func moveMouse(x: Double, y: Double) async -> Bool { log.add("move:\(Int(x)),\(Int(y))"); return true }
        func scroll(dyLines: Double) async -> Bool { log.add("scroll:\(Int(dyLines))"); return true }
        var targetedOK = true
        func targetedKeyChord(_ key: String, pid: pid_t) async -> Bool { log.add("tkey:\(pid):\(key)"); return targetedOK }
        func targetedText(_ text: String, pid: pid_t) async -> Bool { log.add("ttext:\(pid):\(text)"); return targetedOK }
        func targetedScroll(pid: pid_t, x: Double, y: Double, dyLines: Double) async -> Bool {
            log.add("tscroll:\(pid)@\(Int(x)),\(Int(y)):\(Int(dyLines))"); return targetedOK
        }

        func targetedClick(pid: pid_t, x: Double, y: Double, button: String, clickCount: Int) async -> Bool {
            log.add("targeted:\(pid)@\(Int(x)),\(Int(y))"); return targetedOK
        }
    }

    struct Typing: TextTyping {
        let log: Log
        func type(_ text: String) async -> ToolResult { log.add("type:\(text)"); return .success("ok") }
        func type(_ text: String, inBackground pid: pid_t, noteExisting _: Bool) async -> ToolResult {
            log.add("btype:\(pid):\(text)"); return .success("ok")
        }
    }

    struct Handle: UIElementHandle {
        let log: Log
        var summary = "button「发送」"
        var isTextInput = false
        var pressOutcome = PressOutcome.unsupported
        var focusOK = true
        var ownerPID: pid_t?
        func currentFrame() -> CGRect? { CGRect(x: 100, y: 200, width: 40, height: 20) }
        func press() -> PressOutcome { log.add("press"); return pressOutcome }
        func focus() -> Bool { log.add("focus"); return focusOK }
    }

    struct Elements: ElementResolving {
        let table: [String: Handle]
        func element(for ref: String) -> (any UIElementHandle)? { table[ref] }
    }

    struct Scripts: ScriptRunning {
        let log: Log
        func run(command: String, timeout: Duration) async throws -> ScriptResult {
            log.add("script:\(command)"); return ScriptResult(exitCode: 0, output: "")
        }
    }

    struct Shortcuts: ShortcutsRunning {
        let log: Log
        func listNames() async throws -> [String] { [] }
        func run(name: String, input: String?) async throws -> String { log.add("shortcut:\(name)"); return "" }
    }

    static let ownPID = ProcessInfo.processInfo.processIdentifier

    /// 此刻前台(默认 Vela 自己,即对话窗口在前)、最近在用的应用、哪些进程活着、激活成败都由参数定;激活写进同一条日志
    func foreground(log: Log, front: pid_t? = ownPID,
                    target: FrontmostApp? = FrontmostApp(pid: 77, localizedName: "备忘录"),
                    exited: Set<pid_t> = [],
                    activates: Bool = true, keyboardQuiet: Bool = true,
                    pointerOwner: pid_t? = 77) -> ForegroundGuard {
        let resolver = ActionTarget(recent: { target }, running: { pid in
            exited.contains(pid) ? nil : FrontmostApp(pid: pid, localizedName: pid == target?.pid ? target?.localizedName : nil)
        })
        let seen = FakeFront(front) // 激活成功后前台就是它:注入之前还会再核一次
        return ForegroundGuard(frontmostPID: { seen.pid }, target: resolver,
                               activate: { pid in log.add("activate:\(pid)"); if activates { seen.pid = pid }; return activates },
                               awaitIdleInput: { keyboardQuiet }, pointerOwnerPID: { pointerOwner },
                               windowOwner: { _ in seen.pid })
    }

    private func click(_ log: Log, _ guardian: ForegroundGuard, elements: [String: Handle] = [:]) -> ClickTool {
        ClickTool(poster: Poster(log: log), elements: Elements(table: elements), frontmostPID: { 77 },
                  pointOwnerPID: { _ in nil }, screens: { .infinite }, physical: { 0 }, foreground: guardian,
                  windowCovers: { _, _ in true })
    }

    // MARK: - 前台是 Vela:先切再动手

    @Test("press_key:先激活最近在用的应用,再按键")
    func pressKeyActivatesFirst() async {
        let log = Log()
        let result = await PressKeyTool(poster: Poster(log: log), foreground: foreground(log: log))
            .execute(ToolCall(name: "press_key", args: ["key": "cmd+a", "foreground": "true"]))
        #expect(result.ok)
        #expect(log.all == ["activate:77", "key:cmd+a"])
    }

    @Test("type_text 不带 ref:先激活再打字")
    func typeWithoutRefActivatesFirst() async {
        let log = Log()
        let result = await TypeTextTool(typing: Typing(log: log), poster: Poster(log: log), foreground: foreground(log: log))
            .execute(ToolCall(name: "type_text", args: ["text": "你好", "foreground": "true"]))
        #expect(result.ok)
        #expect(log.all == ["activate:77", "type:你好"])
    }

    @Test("click 坐标 move_cursor:先激活再用真鼠标点")
    func coordinateClickActivatesFirst() async {
        let log = Log()
        let result = await click(log, foreground(log: log)).execute(ToolCall(name: "click", args: ["x": "100", "y": "200", "move_cursor": "true"]))
        #expect(result.ok)
        #expect(log.all == ["activate:77", "click:100,200"])
    }

    @Test("click ref:语义通道与坐标回落都不切前台;要了真鼠标才切到元素属主")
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
        #expect(fallback.all == ["press", "targeted:88@120,210"])

        let real = Log()
        _ = await click(real, foreground(log: real), elements: ["e1": Handle(log: real, pressOutcome: .pressed, ownerPID: 88)])
            .execute(ToolCall(name: "click", args: ["ref": "e1", "move_cursor": "true"]))
        #expect(real.all == ["activate:88", "click:120,210"])
    }

    @Test("scroll:先激活再移鼠标、滚动")
    func scrollActivatesFirst() async {
        let log = Log()
        let result = await ScrollTool(poster: Poster(log: log), screens: { .infinite }, foreground: foreground(log: log))
            .execute(ToolCall(name: "scroll", args: ["foreground": "true", "dy": "-3", "x": "10", "y": "20"]))
        #expect(result.ok)
        #expect(log.all == ["activate:77", "move:10,20", "scroll:-3"])
    }

    @Test("type_text 带 ref:先切到输入框的属主,再聚焦、打字")
    func typeWithRefActivatesOwner() async {
        let log = Log()
        let tool = TypeTextTool(typing: Typing(log: log), elements: Elements(table: ["e2": Handle(log: log, isTextInput: true, ownerPID: 88)]),
                                poster: Poster(log: log), foreground: foreground(log: log), frontmostPID: { 88 })
        let result = await tool.execute(ToolCall(name: "type_text", args: ["text": "你好", "ref": "e2", "foreground": "true"]))
        #expect(result.ok)
        #expect(log.all == ["activate:88", "focus", "type:你好"])
    }

    @Test("scroll 只给 ref:先切到元素属主,再移鼠标、滚动")
    func scrollWithRefActivatesOwner() async {
        let log = Log()
        let tool = ScrollTool(poster: Poster(log: log), elements: Elements(table: ["e1": Handle(log: log, ownerPID: 88)]),
                              screens: { .infinite }, foreground: foreground(log: log))
        let result = await tool.execute(ToolCall(name: "scroll", args: ["foreground": "true", "dy": "-3", "ref": "e1"]))
        #expect(result.ok)
        #expect(log.all == ["activate:88", "move:120,210", "scroll:-3"])
    }

    @Test("scroll 不给位置、鼠标下是 Vela 自己的窗口:不滚,提示传 ref 或坐标")
    func scrollWithoutPositionOverSelfRefuses() async {
        let log = Log()
        let result = await ScrollTool(poster: Poster(log: log), screens: { .infinite },
                                      foreground: foreground(log: log, pointerOwner: nil))
            .execute(ToolCall(name: "scroll", args: ["foreground": "true", "dy": "-3"]))
        #expect(result.effect == .refused)
        #expect(result.detail.contains("传 ref 或坐标"))
        #expect(!log.all.contains { $0.hasPrefix("scroll") })
    }

    @Test("run_script:只有界面脚本先切前台,问数据的 AppleScript 与普通命令不切;run_shortcut 不切")
    func scriptsActivateOnlyForInterfaceScripts() async {
        let log = Log()
        let guardian = foreground(log: log)
        let script = RunScriptTool(runner: Scripts(log: log), foreground: guardian)
        let data = "osascript -e 'tell application \"Notes\" to get name of notes'"
        let ui = "osascript -e 'tell application \"System Events\" to keystroke \"a\"'"
        for command in ["git status", data, ui] {
            _ = await script.execute(ToolCall(name: "run_script", args: ["command": command]))
        }
        _ = await RunShortcutTool(runner: Shortcuts(log: log))
            .execute(ToolCall(name: "run_shortcut", args: ["name": "整理"]))
        #expect(log.all == ["script:git status", "script:\(data)", "activate:77", "script:\(ui)", "shortcut:整理"])
    }

    @Test("会动界面的命令的认法:独立命令词 osascript / automator / shortcuts run(含路径、管道与分号之后)或 .scpt/.applescript 文件")
    func appleScriptDetection() {
        let yes = ["osascript -e 'tell app \"Notes\" to activate'", "/usr/bin/osascript -l JavaScript x.js",
                   "echo hi | osascript", "cd ~; osascript run.scpt", "osascript", "./fix.applescript", "open x && OSASCRIPT -e 1",
                   "shortcuts run 整理桌面", "/usr/bin/shortcuts  run x", "automator ~/a.workflow", "cd ~ && /usr/bin/automator -i x w"]
        let no = ["git status", "ls ~/osascript-notes", "grep osascripts log.txt", "cat my.scpt.bak", "echo myosascript",
                  "shortcuts list", "echo shortcuts runner", "ls ~/automator-backup"]
        for command in yes { #expect(RunScriptTool.drivesUI(command), "应认作 AppleScript:\(command)") }
        for command in no { #expect(!RunScriptTool.drivesUI(command), "不应认作 AppleScript:\(command)") }
    }

    @Test("scroll 不给位置:鼠标下是用户切去的别的应用(不是落点应用)就不滚;在目标窗口上照滚")
    func scrollWithoutPositionNeedsTargetUnderPointer() async {
        let target = TaskTarget()
        target.note(pid: 66, name: "Pages")
        let overSlack = Log()
        let refused = await TaskTarget.$current.withValue(target) {
            await ScrollTool(poster: Poster(log: overSlack), screens: { .infinite },
                             foreground: foreground(log: overSlack, front: 66, pointerOwner: 99))
                .execute(ToolCall(name: "scroll", args: ["foreground": "true", "dy": "-3"]))
        }
        #expect(refused.effect == .refused)
        #expect(refused.detail == "鼠标下不是要操作的应用的窗口,这一步没有执行——传 ref 或坐标 x/y 指定在哪里滚")
        #expect(overSlack.all.isEmpty)

        let overPages = Log()
        let scrolled = await TaskTarget.$current.withValue(target) {
            await ScrollTool(poster: Poster(log: overPages), screens: { .infinite },
                             foreground: foreground(log: overPages, front: 66, pointerOwner: 66))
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

    // MARK: - 门控与动作同一解析(带 ref 按元素属主)

    final class Decisions: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [GateDecision] = []
        func add(_ d: GateDecision) { lock.withLock { items.append(d) } }
        var all: [GateDecision] { lock.withLock { items } }
    }

    struct Approve: Approving {
        let log: Log
        func approve(reason: String, alwaysRule: AlwaysRule?) async -> Approval { log.add("approve?"); return .allowed }
    }

    @Test("任务目标是备忘录、ref 属主是终端:type_text 带换行弹终端回车确认,守卫切去的也是终端")
    func gateAndGuardShareLanding() async throws {
        let log = Log()
        let notes = FrontmostApp(pid: 55, localizedName: "备忘录", bundleID: "com.apple.Notes")
        let terminal = FrontmostApp(pid: 70, localizedName: "终端", bundleID: "com.apple.Terminal")
        let apps: [pid_t: FrontmostApp] = [55: notes, 70: terminal]
        let actionTarget = ActionTarget(recent: { notes }, running: { apps[$0] })
        let seen = FakeFront(Self.ownPID)
        let guardian = ForegroundGuard(frontmostPID: { seen.pid }, target: actionTarget,
                                       activate: { pid in log.add("activate:\(pid)"); seen.pid = pid; return true },
                                       pointerOwnerPID: { nil })
        let table = Elements(table: ["e3": Handle(log: log, isTextInput: true, ownerPID: 70)])
        let typing = TypeTextTool(typing: Typing(log: log), elements: table, poster: Poster(log: log),
                                  foreground: guardian, frontmostPID: { 70 })
        let decisions = Decisions()
        // 与真机同一种装配:落点解析包在门控外,门控按 actionTarget.bundleID(调用里 = 这次的落点)判
        let gated = GatedExecutor(inner: ToolRegistry(tools: [typing]), gate: RuleTableGateKeeper(), approver: Approve(log: log),
                                  frontmostBundleID: { actionTarget.bundleID }, onDecision: { decisions.add($0) })
        let chain = LandingExecutor(inner: gated, target: actionTarget, elements: table)
        let task = TaskTarget()
        task.note(pid: 55, name: "备忘录")
        let result = try await TaskTarget.$current.withValue(task) {
            try await chain.execute(ToolCall(name: "type_text", args: ["text": "ls\n", "ref": "e3", "foreground": "true"]))
        }
        #expect(result.ok)
        #expect(decisions.all.map(\.ruleID) == ["terminal-enter"])
        #expect(log.all == ["approve?", "activate:70", "focus", "type:ls\n"])
    }

    // MARK: - 这件任务的目标(TaskTarget)

    @Test("任务目标与最近在前台的一致:切到它")
    func taskTargetMatches() async {
        let log = Log()
        let target = TaskTarget()
        target.note(pid: 77, name: "备忘录")
        let result = await TaskTarget.$current.withValue(target) {
            await PressKeyTool(poster: Poster(log: log), foreground: foreground(log: log))
                .execute(ToolCall(name: "press_key", args: ["key": "enter", "foreground": "true"]))
        }
        #expect(result.ok)
        #expect(log.all == ["activate:77", "key:enter"])
    }

    @Test("最近在前台的换成别的应用(用户中途点了 Slack):动作仍切到这件任务的目标;经注册表(Task 继承)也一样")
    func taskTargetWinsOverRecent() async {
        let log = Log()
        let target = TaskTarget()
        target.note(pid: 66, name: "Pages")
        let registry = ToolRegistry(tools: [PressKeyTool(poster: Poster(log: log), foreground: foreground(log: log))])
        let result = await TaskTarget.$current.withValue(target) {
            await registry.execute(ToolCall(name: "press_key", args: ["key": "enter", "foreground": "true"]))
        }
        #expect(result.ok)
        #expect(log.all == ["activate:66", "key:enter"])
    }

    @Test("目标切不过去(已退出等):失败文案说出任务目标的名字")
    func taskTargetActivationFailureNamesTarget() async {
        let log = Log()
        let target = TaskTarget()
        target.note(pid: 66, name: "Pages")
        let result = await TaskTarget.$current.withValue(target) {
            await PressKeyTool(poster: Poster(log: log), foreground: foreground(log: log, activates: false))
                .execute(ToolCall(name: "press_key", args: ["key": "enter", "foreground": "true"]))
        }
        #expect(result.detail.hasPrefix("没能把「Pages」切到前台"))
        #expect(log.all == ["activate:66"])
    }

    /// 前台序列:每读一次取下一个(launch 前一次、查不到进程时一次)
    final class Fronts: @unchecked Sendable {
        private let lock = NSLock()
        private var queue: [TaskTarget.App?]
        init(_ queue: [TaskTarget.App?]) { self.queue = queue }
        func next() -> TaskTarget.App? { lock.withLock { queue.isEmpty ? nil : queue.removeFirst() } }
    }

    @Test("open_app 查不到进程:退回打开后换上来的新前台当目标")
    func openAppFallsBackToNewFrontmost() async {
        let target = TaskTarget()
        let fronts = Fronts([TaskTarget.App(pid: 10, name: "访达"), TaskTarget.App(pid: 44, name: "计算器")])
        let tool = OpenAppTool(readiness: { _, _ in .ready }, launch: { _, _ in .opened(appPath: nil) },
                               runningApp: { _, _ in nil }, frontmostApp: { fronts.next() },
                               awaitIdleInput: { true })
        _ = await TaskTarget.$current.withValue(target) {
            await tool.execute(ToolCall(name: "open_app", args: ["name": "Calculator", "show": "true"]))
        }
        #expect(target.app == TaskTarget.App(pid: 44, name: "计算器"))
    }

    @Test("open_app 查不到进程、前台也没换:不认旧前台,清掉目标等下一次观察重新记")
    func openAppClearsTargetWhenUnrecognized() async {
        let target = TaskTarget()
        target.note(pid: 66, name: "Safari")
        let finder = TaskTarget.App(pid: 10, name: "访达")
        let fronts = Fronts([finder, finder])
        let tool = OpenAppTool(readiness: { _, _ in .ready }, launch: { _, _ in .opened(appPath: nil) },
                               runningApp: { _, _ in nil }, frontmostApp: { fronts.next() },
                               awaitIdleInput: { true })
        let result = await TaskTarget.$current.withValue(target) {
            await tool.execute(ToolCall(name: "open_app", args: ["name": "Calculator"]))
        }
        #expect(result.ok)
        #expect(target.app == nil)
    }

    @Test("open_app 带回 .app 路径:按路径取 bundleID 查进程")
    func openAppUsesLaunchedPathBundleID() async {
        let target = TaskTarget()
        let tool = OpenAppTool(readiness: { _, _ in .ready },
                               launch: { _, _ in .opened(appPath: "/System/Applications/Calculator.app") },
                               runningApp: { _, bundleID in
                                   bundleID == "com.apple.calculator" ? TaskTarget.App(pid: 45, name: "计算器") : nil
                               },
                               frontmostApp: { nil })
        _ = await TaskTarget.$current.withValue(target) {
            await tool.execute(ToolCall(name: "open_app", args: ["name": "计算机"]))
        }
        #expect(target.app == TaskTarget.App(pid: 45, name: "计算器"))
    }

    @Test("open_app 成功:这件任务的目标改成打开的应用")
    func openAppRetargets() async {
        let target = TaskTarget()
        target.note(pid: 66, name: "Safari")
        let tool = OpenAppTool(readiness: { _, _ in .ready }, launch: { _, _ in .opened(appPath: nil) },
                               runningApp: { _, _ in TaskTarget.App(pid: 55, name: "备忘录") }, frontmostApp: { nil })
        let result = await TaskTarget.$current.withValue(target) {
            await tool.execute(ToolCall(name: "open_app", args: ["name": "备忘录"]))
        }
        #expect(result.ok)
        #expect(target.app == TaskTarget.App(pid: 55, name: "备忘录"))
    }

    @Test("参数或权限不过:不切前台")
    func checksBeforeActivation() async {
        let log = Log()
        let noPermission = ClickTool(poster: Poster(log: log, canPostEvents: false), elements: Elements(table: [:]),
                                     frontmostPID: { 77 }, pointOwnerPID: { _ in nil }, screens: { .infinite },
                                     physical: { 0 }, foreground: foreground(log: log))
        #expect(await noPermission.execute(ToolCall(name: "click", args: ["x": "1", "y": "2"])).effect == .rejected)
        _ = await PressKeyTool(poster: Poster(log: log), foreground: foreground(log: log))
            .execute(ToolCall(name: "press_key", args: ["key": "不是键"]))
        #expect(log.all.isEmpty)
    }

    // MARK: - 切不过去:这一步不执行

    @Test("取不到要操作的应用:工具失败、提示先 open_app,按键没发")
    func noTargetRefuses() async {
        let log = Log()
        let result = await PressKeyTool(poster: Poster(log: log), foreground: foreground(log: log, target: nil))
            .execute(ToolCall(name: "press_key", args: ["key": "enter", "foreground": "true"]))
        #expect(!result.ok)
        #expect(result.effect == .refused)
        #expect(result.detail == "前台是 Vela 的对话窗口,不知道要操作哪个应用,这一步没有执行——先用 open_app 打开要操作的应用")
        #expect(log.all.isEmpty)
    }

    @Test("用户还在打字(等到上限仍没停):不切走、不动手")
    func typingUserRefuses() async {
        let log = Log()
        let result = await PressKeyTool(poster: Poster(log: log), foreground: foreground(log: log, keyboardQuiet: false))
            .execute(ToolCall(name: "press_key", args: ["key": "enter", "foreground": "true"]))
        #expect(result.effect == .refused)
        #expect(result.detail == "你还在操作,没有切到「备忘录」,这一步没有执行——停手后再试")
        #expect(log.all.isEmpty)
    }

    @Test("激活等不到:工具失败、说出应用名,字没打")
    func activationTimeoutRefuses() async {
        let log = Log()
        let result = await TypeTextTool(typing: Typing(log: log), poster: Poster(log: log),
                                        foreground: foreground(log: log, activates: false))
            .execute(ToolCall(name: "type_text", args: ["text": "x", "foreground": "true"]))
        #expect(!result.ok)
        #expect(result.detail == "没能把「备忘录」切到前台,这一步没有执行——可以先用 open_app 打开它再试")
        #expect(log.all == ["activate:77"])
    }

    @Test("任务目标已退出:不切、不动手,提示 open_app 重新打开")
    func exitedTargetRefuses() async {
        let log = Log()
        let target = TaskTarget()
        target.note(pid: 66, name: "Pages")
        let result = await TaskTarget.$current.withValue(target) {
            await PressKeyTool(poster: Poster(log: log), foreground: foreground(log: log, exited: [66]))
                .execute(ToolCall(name: "press_key", args: ["key": "enter", "foreground": "true"]))
        }
        #expect(result.effect == .refused)
        #expect(result.detail == "要操作的「Pages」已经退出,这一步没有执行——先用 open_app 重新打开它")
        #expect(log.all.isEmpty)
    }

    // MARK: - 用户自己切去了别的应用(前台不是 Vela)

    @Test("有任务目标、用户切到了 Slack(前台不是 Vela):等停手后照样切回目标再动手")
    func userSwitchedAwaySwitchesBackToTarget() async {
        let log = Log()
        let target = TaskTarget()
        target.note(pid: 66, name: "Pages")
        let slack = FrontmostApp(pid: 99, localizedName: "Slack")
        let result = await TaskTarget.$current.withValue(target) {
            await PressKeyTool(poster: Poster(log: log), foreground: foreground(log: log, front: 99, target: slack))
                .execute(ToolCall(name: "press_key", args: ["key": "enter", "foreground": "true"]))
        }
        #expect(result.ok)
        #expect(log.all == ["activate:66", "key:enter"])
    }

    @Test("用户切到别处又在打字:等到上限仍没停,不切回目标、不动手")
    func userTypingElsewhereRefuses() async {
        let log = Log()
        let target = TaskTarget()
        target.note(pid: 66, name: "Pages")
        let result = await TaskTarget.$current.withValue(target) {
            await PressKeyTool(poster: Poster(log: log),
                               foreground: foreground(log: log, front: 99, keyboardQuiet: false))
                .execute(ToolCall(name: "press_key", args: ["key": "enter", "foreground": "true"]))
        }
        #expect(result.detail == "你还在操作,没有切到「Pages」,这一步没有执行——停手后再试")
        #expect(log.all.isEmpty)
    }

    // MARK: - 前台已是动作目标:不动(语音路径、open_app 之后)

    @Test("前台本来就是要操作的应用:不激活,照常动手")
    func notSelfFrontmostIsNoOp() async {
        let log = Log()
        let guardian = foreground(log: log, front: 77)
        _ = await PressKeyTool(poster: Poster(log: log), foreground: guardian)
            .execute(ToolCall(name: "press_key", args: ["key": "enter", "foreground": "true"]))
        _ = await TypeTextTool(typing: Typing(log: log), poster: Poster(log: log), foreground: guardian)
            .execute(ToolCall(name: "type_text", args: ["text": "x", "foreground": "true"]))
        #expect(log.all == ["key:enter", "type:x"])
    }
}
