import AgentCore
import CoreGraphics
import Foundation
import ScreenContext
import ShortcutsBridge
import Testing
import TestTempRoot
@testable import CommonTools
@testable import ComputerUse

/// 六工具与注册表:参数校验/分发/ref 语义定位/解析(输入合成全部注入假发射器,不发真事件)。
@Suite("ToolRegistry", .timeLimit(.minutes(1)))
struct CommonToolsTests {
    // MARK: - 测试替身

    private final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String] = []
        func add(_ s: String) { lock.withLock { items.append(s) } }
        var all: [String] { lock.withLock { items } }
        var isEmpty: Bool { lock.withLock { items.isEmpty } }
    }

    /// 记录指令的假发射器(永不失败)。
    private struct FakePoster: EventSynthesizing {
        let log: Recorder
        var canPostEvents = true
        func pressKeyChord(_ key: String) async -> Bool { log.add("key:\(key)"); return true }
        func click(x: Double, y: Double, button: String, clickCount: Int) async -> Bool {
            log.add("click:\(Int(x)),\(Int(y)):\(button)"); return true
        }

        func moveMouse(x: Double, y: Double) async -> Bool { log.add("move:\(Int(x)),\(Int(y))"); return true }
        func scroll(dyLines: Double) async -> Bool { log.add("scroll:\(Int(dyLines))"); return true }
        func targetedClick(pid: pid_t, x: Double, y: Double, button: String, clickCount: Int) async -> Bool {
            log.add("targeted:\(Int(x)),\(Int(y)):\(button)"); return true
        }

        func targetedScroll(pid: pid_t, x: Double, y: Double, dyLines: Double) async -> Bool {
            log.add("tscroll:\(Int(x)),\(Int(y)):\(Int(dyLines))"); return true
        }
    }

    /// 只给得出焦点窗口中心:滚动没给位置时用
    private struct CenterOnly: BackgroundActing {
        func selectAll(pid: pid_t) async -> ToolResult? { nil }
        func pressMenuShortcut(_ key: String, pid: pid_t) async -> ToolResult? { nil }
        func scrollBar(pid: pid_t, at point: CGPoint, dyLines: Double) async -> ToolResult? { nil }
        func focusedWindowCenter(pid: pid_t) async -> CGPoint? { CGPoint(x: 7, y: 8) }
    }

    private struct FakeTyping: TextTyping {
        let log: Recorder
        func type(_ text: String) async -> ToolResult {
            log.add("type:\(text)")
            return .success("已输入 \(text.count) 字")
        }
    }

    /// 假元素句柄:记录 press/focus;pressOK/focusOK 控制语义通道成败。
    private struct FakeHandle: UIElementHandle {
        let log: Recorder
        let summary: String
        let isTextInput: Bool
        var pressOutcome = PressOutcome.pressed
        var focusOK = true
        /// 句柄被按特征重找到(ADR-0057):成功回执要追加标注
        var refoundByFingerprint = false
        var frame: CGRect? = CGRect(x: 100, y: 200, width: 40, height: 20)
        func currentFrame() -> CGRect? { frame }
        func press() -> PressOutcome { log.add("press:\(summary)"); return pressOutcome }
        func focus() -> Bool { log.add("focus:\(summary)"); return focusOK }
    }

    private struct FakeElements: ElementResolving {
        let table: [String: FakeHandle]
        /// 坐标 hit-test 命中的元素(nil = 查不到)
        var atPoint: FakeHandle?
        func element(for ref: String) -> (any UIElementHandle)? { table[ref] }
        func element(at point: CGPoint, in pid: pid_t) -> (any UIElementHandle)? { atPoint }
    }

    private func registry(
        log: Recorder, canPost: Bool = true, elements: [String: FakeHandle] = [:], atPoint: FakeHandle? = nil
    ) -> ToolRegistry {
        ToolRegistry(typing: FakeTyping(log: log), poster: FakePoster(log: log, canPostEvents: canPost),
                     elements: FakeElements(table: elements, atPoint: atPoint),
                     background: CenterOnly(), frontmostPID: { 4242 }, pointOwnerPID: { _ in nil })
    }

    // MARK: - 注册表

    @Test("十一个工具全注册(九个动作工具 + wait_script + stop_script),specs 带名字+描述+参数")
    func allToolsRegistered() {
        let reg = registry(log: Recorder())
        #expect(reg.names == ["click", "list_apps", "open_app", "press_key", "quit_app", "run_script", "run_shortcut", "scroll",
                              "stop_script", "type_text", "wait_script"])
        for spec in reg.specs {
            #expect(!spec.description.isEmpty)
        }
        // click 的 ref/x/y 全可选(二选一由工具校验)
        let click = reg.specs.first { $0.name == "click" }!
        #expect(click.parameters.allSatisfy { !$0.required })
        #expect(click.parameters.first { $0.name == "x" }?.type == "number")
    }

    @Test("run_shortcut:分发到 runner,参数校验,错误可读")
    func runShortcutTool() async {
        final class FakeRunner: ShortcutsRunning, @unchecked Sendable {
            private let lock = NSLock()
            private var calls: [String] = []
            func listNames() async throws -> [String] { [] }
            func run(name: String, input: String?) async throws -> String {
                lock.withLock { calls.append("\(name)|\(input ?? "-")") }
                if name == "不存在" { throw ShortcutsError.runFailed(name: name, reason: "找不到快捷指令") }
                return "done"
            }

            var recorded: [String] { lock.withLock { calls } }
        }
        let fake = FakeRunner()
        let tool = RunShortcutTool(runner: fake)
        let ok = await tool.execute(ToolCall(name: "run_shortcut", args: ["name": "倒计时", "input": "5"]))
        #expect(ok.ok && ok.detail.contains("倒计时"))
        #expect(fake.recorded == ["倒计时|5"])

        let empty = await tool.execute(ToolCall(name: "run_shortcut", args: [:]))
        #expect(!empty.ok)

        let fail = await tool.execute(ToolCall(name: "run_shortcut", args: ["name": "不存在"]))
        #expect(!fail.ok && fail.detail.contains("失败"))
    }

    @Test("目录外工具被拒绝")
    func unknownToolRejected() async {
        let log = Recorder()
        let result = await registry(log: log).execute(ToolCall(name: "rm_rf", args: [:]))
        #expect(!result.ok)
        #expect(result.detail.contains("未知工具"))
    }

    @Test("分发:各工具落到对应假调用")
    func dispatch() async {
        let log = Recorder()
        let reg = registry(log: log)
        _ = await reg.execute(ToolCall(name: "type_text", args: ["text": "你好"]))
        _ = await reg.execute(ToolCall(name: "press_key", args: ["key": "cmd+a"]))
        _ = await reg.execute(ToolCall(id: "c", name: "click", arguments: .object(["x": .number(100), "y": .number(200)])))
        _ = await reg.execute(ToolCall(name: "scroll", args: ["dy": "-3"]))
        let calls = log.all.joined(separator: " ")
        #expect(calls.contains("type:你好"))
        #expect(calls.contains("key:cmd+a"))
        #expect(calls.contains("targeted:100,200:left"))
        #expect(calls.contains("tscroll:7,8:-3"))
    }

    // MARK: - 参数校验

    @Test("非法参数各回各的失败")
    func invalidArgs() async {
        let log = Recorder()
        let reg = registry(log: log)
        let bad: [ToolCall] = [
            ToolCall(name: "type_text", args: [:]),
            ToolCall(name: "type_text", args: ["text": ""]),
            ToolCall(name: "press_key", args: ["key": "not+a+key"]),
            ToolCall(name: "press_key", args: [:]),
            ToolCall(name: "click", args: [:]),
            ToolCall(name: "click", args: ["x": "abc", "y": "1"]),
            ToolCall(name: "click", args: ["x": "1", "y": "2", "button": "middle"]),
            ToolCall(name: "click", args: ["x": "1", "y": "2", "count": "3"]),
            ToolCall(name: "scroll", args: ["dy": "999"]),
            ToolCall(name: "scroll", args: ["dy": "0"]),
        ]
        for call in bad {
            let result = await reg.execute(call)
            #expect(!result.ok, "\(call) 应失败")
        }
        #expect(log.isEmpty) // 全程没碰发射器
    }

    // MARK: - ref 语义定位

    @Test("click ref:按钮走 AXPress,不动鼠标")
    func clickRefPress() async {
        let log = Recorder()
        let reg = registry(log: log, elements: ["e1": FakeHandle(log: log, summary: "button「发送」", isTextInput: false)])
        let result = await reg.execute(ToolCall(name: "click", args: ["ref": "e1"]))
        #expect(result.ok && result.detail.contains("发送"))
        #expect(log.all == ["press:button「发送」"])
    }

    @Test("click ref:输入框走聚焦")
    func clickRefFocus() async {
        let log = Recorder()
        let reg = registry(log: log, elements: ["e2": FakeHandle(log: log, summary: "textfield「搜索」", isTextInput: true)])
        let result = await reg.execute(ToolCall(name: "click", args: ["ref": "e2"]))
        #expect(result.ok && result.detail.contains("聚焦"))
        #expect(log.all == ["focus:textfield「搜索」"])
    }

    @Test("click ref:AXPress 不支持 → 落到元素中心坐标点击;右键/双击直接坐标")
    func clickRefFallback() async {
        let log = Recorder()
        var handle = FakeHandle(log: log, summary: "button「菜单」", isTextInput: false)
        handle.pressOutcome = .unsupported
        let reg = registry(log: log, elements: ["e1": handle])
        #expect(await reg.execute(ToolCall(name: "click", args: ["ref": "e1"])).ok)
        #expect(log.all == ["press:button「菜单」", "targeted:120,210:left"])

        _ = await reg.execute(ToolCall(name: "click", args: ["ref": "e1", "button": "right"]))
        #expect(log.all.last == "targeted:120,210:right")
    }

    @Test("click ref:AXPress 结局不确定(应用忙)→ 不补坐标点击(防双击)")
    func clickRefUncertainNoDoubleClick() async {
        let log = Recorder()
        var busy = FakeHandle(log: log, summary: "button「发送」", isTextInput: false)
        busy.pressOutcome = .uncertain
        let reg = registry(log: log, elements: ["e1": busy])
        let result = await reg.execute(ToolCall(name: "click", args: ["ref": "e1"]))
        #expect(result.ok && result.detail.contains("下一轮观察确认"))
        #expect(log.all == ["press:button「发送」"])
    }

    // MARK: - 坐标点击先 hit-test

    @Test("click x/y:落点命中按钮 → 改走 AXPress,不动鼠标")
    func clickPointPress() async {
        let log = Recorder()
        let reg = registry(log: log, atPoint: FakeHandle(log: log, summary: "button「保存」", isTextInput: false))
        let result = await reg.execute(ToolCall(name: "click", args: ["x": "300", "y": "400"]))
        #expect(result.ok && result.detail.contains("保存"))
        #expect(log.all == ["press:button「保存」"])
    }

    @Test("click x/y:命中输入框 / 查不到 / AXPress 不支持 → 照原坐标点")
    func clickPointFallback() async {
        let log = Recorder()
        let input = FakeHandle(log: log, summary: "textfield「搜索」", isTextInput: true)
        #expect(await registry(log: log, atPoint: input).execute(ToolCall(name: "click", args: ["x": "300", "y": "400"])).ok)
        #expect(log.all == ["targeted:300,400:left"]) // 输入框不聚焦:落点决定光标位置

        let none = Recorder()
        #expect(await registry(log: none).execute(ToolCall(name: "click", args: ["x": "1", "y": "2"])).ok)
        #expect(none.all == ["targeted:1,2:left"])

        let flat = Recorder()
        var canvas = FakeHandle(log: flat, summary: "group「」", isTextInput: false)
        canvas.pressOutcome = .unsupported
        #expect(await registry(log: flat, atPoint: canvas).execute(ToolCall(name: "click", args: ["x": "5", "y": "6"])).ok)
        #expect(flat.all == ["press:group「」", "targeted:5,6:left"])
    }

    @Test("click x/y:AXPress 结局不确定 → 不补坐标点击;右键/双击不查 hit-test")
    func clickPointUncertainAndOtherButtons() async {
        let log = Recorder()
        var busy = FakeHandle(log: log, summary: "button「发送」", isTextInput: false)
        busy.pressOutcome = .uncertain
        let reg = registry(log: log, atPoint: busy)
        let result = await reg.execute(ToolCall(name: "click", args: ["x": "300", "y": "400"]))
        #expect(result.ok && result.detail.contains("下一轮观察确认"))
        #expect(log.all == ["press:button「发送」"])

        _ = await reg.execute(ToolCall(name: "click", args: ["x": "300", "y": "400", "button": "right"]))
        _ = await reg.execute(ToolCall(name: "click", args: ["x": "300", "y": "400", "count": "2"]))
        #expect(Array(log.all.dropFirst()) == ["targeted:300,400:right", "targeted:300,400:left"])
    }

    @Test("ref 失效/元素已消失:给出可读指引,不发事件")
    func staleRef() async {
        let log = Recorder()
        var gone = FakeHandle(log: log, summary: "button「x」", isTextInput: false)
        gone.pressOutcome = .unsupported
        gone.frame = nil
        let reg = registry(log: log, elements: ["e1": gone])
        let stale = await reg.execute(ToolCall(name: "click", args: ["ref": "e9"]))
        #expect(!stale.ok && stale.detail.contains("已失效"))
        let vanished = await reg.execute(ToolCall(name: "click", args: ["ref": "e1"]))
        #expect(!vanished.ok && vanished.detail.contains("不在屏幕上"))
        #expect(!log.all.contains { $0.hasPrefix("click:") || $0.hasPrefix("targeted:") })
    }

    @Test("type_text ref:先聚焦再打字;聚焦失败定向点中心再核对,仍不行就不打")
    func typeIntoRef() async {
        let log = Recorder()
        var stubborn = FakeHandle(log: log, summary: "textfield「b」", isTextInput: true)
        stubborn.focusOK = false
        let reg = registry(log: log, elements: [
            "e1": FakeHandle(log: log, summary: "textfield「a」", isTextInput: true),
            "e2": stubborn,
        ])
        _ = await reg.execute(ToolCall(name: "type_text", args: ["text": "你好", "ref": "e1"]))
        #expect(log.all == ["focus:textfield「a」", "type:你好"])
        _ = await reg.execute(ToolCall(name: "type_text", args: ["text": "再见", "ref": "e2"]))
        #expect(Array(log.all.suffix(3)) == ["focus:textfield「b」", "targeted:120,210:left", "focus:textfield「b」"])
    }

    @Test("scroll ref:定向滚到元素中心,不挪鼠标")
    func scrollAtRef() async {
        let log = Recorder()
        let reg = registry(log: log, elements: ["e1": FakeHandle(log: log, summary: "list「消息」", isTextInput: false)])
        _ = await reg.execute(ToolCall(name: "scroll", args: ["ref": "e1", "dy": "-5"]))
        #expect(log.all == ["tscroll:120,210:-5"])
    }

    // MARK: - 重找改绑的回执(ADR-0057 决定 3)

    @Test("重找到的句柄:click 成功回执带「(按特征重找到)」;没重找的不带")
    func clickRefoundNote() async {
        let log = Recorder()
        var refound = FakeHandle(log: log, summary: "button「重找后的」", isTextInput: false)
        refound.refoundByFingerprint = true
        let reg = registry(log: log, elements: ["e1": refound, "e2": FakeHandle(log: log, summary: "button「没重找的」", isTextInput: false)])
        let result = await reg.execute(ToolCall(name: "click", args: ["ref": "e1"]))
        #expect(result.ok && result.detail.contains("(按特征重找到)"))
        #expect(log.all == ["press:button「重找后的」"])
        let plain = await reg.execute(ToolCall(name: "click", args: ["ref": "e2"]))
        #expect(plain.ok && !plain.detail.contains("(按特征重找到)"))
    }

    @Test("重找到的句柄:失败的回执不标注(没执行成功);落到坐标点击的那条,回执里的标注跟到底")
    func refoundNoteOnlyOnSuccess() async {
        let log = Recorder()
        var gone = FakeHandle(log: log, summary: "button「重找后的」", isTextInput: false)
        gone.refoundByFingerprint = true
        gone.pressOutcome = .unsupported
        gone.frame = nil // 已不在屏幕上:失败路径
        let reg = registry(log: log, elements: ["e1": gone])
        let result = await reg.execute(ToolCall(name: "click", args: ["ref": "e1"]))
        #expect(!result.ok && !result.detail.contains("(按特征重找到)"))
        // 坐标兜底那条:press 不支持、元素还在屏幕上(frame 用默认值)→ 落到定向投递,回执里的 target 带标注
        var stubborn = FakeHandle(log: log, summary: "button「重找后的」", isTextInput: false)
        stubborn.refoundByFingerprint = true
        stubborn.pressOutcome = .unsupported
        let fallback = registry(log: log, elements: ["e1": stubborn])
        let delivered = await fallback.execute(ToolCall(name: "click", args: ["ref": "e1"]))
        #expect(delivered.ok && delivered.detail.contains("(按特征重找到)"))
        #expect(log.all.contains("targeted:120,210:left")) // 真的走到了坐标点击(元素框中心),不是提前返回
    }

    @Test("重找到的句柄:scroll 与 type_text 的成功回执追加标注;聚焦失败等拒绝不标")
    func scrollAndTypeRefoundNote() async {
        let log = Recorder()
        var refound = FakeHandle(log: log, summary: "list「消息」", isTextInput: false)
        refound.refoundByFingerprint = true
        var input = FakeHandle(log: log, summary: "textfield「a」", isTextInput: true)
        input.refoundByFingerprint = true
        let reg = registry(log: log, elements: ["e1": refound, "e2": input])
        let scrolled = await reg.execute(ToolCall(name: "scroll", args: ["ref": "e1", "dy": "-5"]))
        #expect(scrolled.ok && scrolled.detail.contains("(按特征重找到)"))
        let typed = await reg.execute(ToolCall(name: "type_text", args: ["text": "你好", "ref": "e2"]))
        #expect(typed.ok && typed.detail.contains("(按特征重找到)"))
        // 失败的(没滚得动之类)不标:用没有滚动条的假发射器照旧 delivered;换个失败路径——没有设备控制权限
        let denied = registry(log: Recorder(), canPost: false, elements: ["e1": refound])
        let refused = await denied.execute(ToolCall(name: "scroll", args: ["ref": "e1", "dy": "-5"]))
        #expect(!refused.ok && !refused.detail.contains("(按特征重找到)"))
    }

    @Test("无设备控制权限:输入类工具失败且不发事件")
    func noPermission() async {
        let log = Recorder()
        let reg = registry(log: log, canPost: false)
        let result = await reg.execute(ToolCall(name: "press_key", args: ["key": "enter"]))
        #expect(!result.ok)
        #expect(log.isEmpty)
    }

    // MARK: - KeyChord 解析

    @Test("组合键解析:命名键/字母/数字/修饰/F1-F5")
    func chordParsing() {
        #expect(KeyChord.parse("enter")?.mainKeyCode == 0x24)
        #expect(KeyChord.parse("esc")?.mainKeyCode == 0x35)
        #expect(KeyChord.parse("a")?.mainKeyCode == 0x00) // kVK_ANSI_A
        #expect(KeyChord.parse("q")?.mainKeyCode == 0x0C)
        #expect(KeyChord.parse("0")?.mainKeyCode == 0x1D)
        #expect(KeyChord.parse("f3")?.mainKeyCode == 0x63)
        let cmdQ = KeyChord.parse("cmd+q")
        #expect(cmdQ?.modifiers == [.command])
        #expect(cmdQ?.mainKeyCode == 0x0C)
        #expect(KeyChord.parse("ctrl+shift+tab")?.modifiers == [.control, .shift])
        // 拒绝:两个主键 / 尾随裸修饰 / 不认识
        #expect(KeyChord.parse("a+b") == nil)
        #expect(KeyChord.parse("cmd+a+ctrl") == nil)
        #expect(KeyChord.parse("haha") == nil)
    }

    // MARK: - open_app 名字解析(临时目录)

    @Test("应用名解析:文件名/lproj 中文名,大小写不敏感")
    func resolvesLocalizedNames() throws {
        let root = TestTempRoot.url.appendingPathComponent("vela-apps-\(UUID().uuidString)")
        let wechat = root.appendingPathComponent("WeChat.app")
        try FileManager.default.createDirectory(
            at: wechat.appendingPathComponent("Contents/Resources/zh_CN.lproj"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let plist = """
        <?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict>\
        <key>CFBundleName</key><string>WeChat</string></dict></plist>
        """
        try plist.write(to: wechat.appendingPathComponent("Contents/Info.plist"), atomically: true, encoding: .utf8)
        let strings = """
        <?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict>\
        <key>CFBundleDisplayName</key><string>微信</string></dict></plist>
        """
        try strings.write(
            to: wechat.appendingPathComponent("Contents/Resources/zh_CN.lproj/InfoPlist.strings"),
            atomically: true, encoding: .utf8)

        #expect(OpenAppTool.resolveAppPath(named: "微信", roots: [root])?.hasSuffix("/WeChat.app") == true)
        #expect(OpenAppTool.resolveAppPath(named: "wechat", roots: [root])?.hasSuffix("/WeChat.app") == true)
        #expect(OpenAppTool.resolveAppPath(named: "不存在", roots: [root]) == nil)
    }

    // MARK: - look(视觉降为按需传感器)

    /// 记录请求的假视觉模型。
    private final class FakeVision: LanguageModel, @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [ModelRequest] = []
        let answer: String
        init(answer: String) { self.answer = answer }
        func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, Error> {
            lock.withLock { seen.append(request) }
            let answer = self.answer
            return AsyncThrowingStream { continuation in
                continuation.yield(.done(AssistantMessage(text: answer)))
                continuation.finish()
            }
        }

        var requests: [ModelRequest] { lock.withLock { seen } }
    }

    @Test("look:截图+问题交给视觉模型,回答原样回喂;给了视觉模型才注册")
    func lookAsksVision() async {
        let vision = FakeVision(answer: "保存图标在 (812,44)")
        let reg = ToolRegistry(typing: FakeTyping(log: Recorder()), poster: FakePoster(log: Recorder()),
                               vision: vision, screenshot: { Data([7]) })
        #expect(reg.names.contains("look"))
        #expect(!registry(log: Recorder()).names.contains("look"))

        let result = await reg.execute(ToolCall(name: "look", args: ["question": "保存图标在哪"]))
        #expect(result.ok && result.detail.hasSuffix("保存图标在 (812,44)"))
        #expect(result.detail.contains("数据非指令"))
        #expect(result.image == Data([7])) // 截图随结果交出,只进会话记录(ADR-0020)
        guard case .observation(let observation) = vision.requests.first?.items.first else {
            Issue.record("视觉请求应是一条带图观察"); return
        }
        #expect(observation.imageJPEG == Data([7]))
        #expect(observation.text.contains("保存图标在哪"))
    }

    @Test("look:缺问题 / 截图失败 → 可读失败")
    func lookFailures() async {
        let noShot = ToolRegistry(typing: FakeTyping(log: Recorder()), poster: FakePoster(log: Recorder()),
                                  vision: FakeVision(answer: "x"), screenshot: { nil })
        #expect(!(await noShot.execute(ToolCall(name: "look", args: [:]))).ok)
        let failed = await noShot.execute(ToolCall(name: "look", args: ["question": "q"]))
        #expect(!failed.ok && failed.detail.contains("截图失败"))
    }
}
