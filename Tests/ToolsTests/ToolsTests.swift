import CoreGraphics
import Foundation
import Testing
import ScreenContext
import ShortcutsBridge
@testable import Tools

/// 九工具与注册表:参数校验/分发/解析(输入合成全部注入假发射器,不发真事件)。
@Suite("ToolRegistry")
struct ToolsTests {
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
    }

    private struct FakeTyping: TextTyping {
        let log: Recorder
        func type(_ text: String) async -> ToolResult {
            log.add("type:\(text)")
            return .success("已输入 \(text.count) 字")
        }
    }

    private func registry(log: Recorder, canPost: Bool = true) -> ToolRegistry {
        ToolRegistry(typing: FakeTyping(log: log), poster: FakePoster(log: log, canPostEvents: canPost))
    }

    // MARK: - 注册表

    @Test("十工具全注册,descriptors 带名字+描述+参数")
    func tenToolsRegistered() {
        let log = Recorder()
        let reg = registry(log: log)
        #expect(reg.names.count == 12)
        #expect(reg.names.contains("run_shortcut"))
        #expect(reg.names.contains("click_element"))
        #expect(reg.names.contains("find_elements"))
        for d in reg.descriptors {
            #expect(!d.description.isEmpty)
        }
        // 抽查 schema:click 有 x/y 数字参数,button 非必填
        let click = reg.descriptors.first { $0.name == "click" }!
        #expect(click.parameters.count == 3)
        #expect(click.parameters[0].type == "number")
        #expect(click.parameters.first { $0.name == "button" }?.required == false)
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
        let ok = await tool.execute(AgentAction(tool: "run_shortcut", args: ["name": "倒计时", "input": "5"]))
        #expect(ok.ok && ok.detail.contains("倒计时"))
        #expect(fake.recorded == ["倒计时|5"])

        let empty = await tool.execute(AgentAction(tool: "run_shortcut", args: [:]))
        #expect(!empty.ok)

        let fail = await tool.execute(AgentAction(tool: "run_shortcut", args: ["name": "不存在"]))
        #expect(!fail.ok && fail.detail.contains("失败"))
    }

    @Test("目录外工具被拒绝")
    func unknownToolRejected() async {
        let log = Recorder()
        let result = await registry(log: log).execute(AgentAction(tool: "rm_rf", args: [:]))
        #expect(!result.ok)
        #expect(result.detail.contains("未知工具"))
    }

    @Test("分发:各工具落到对应假调用")
    func dispatch() async {
        let log = Recorder()
        let reg = registry(log: log)
        _ = await reg.execute(AgentAction(tool: "type_text", args: ["text": "你好"]))
        _ = await reg.execute(AgentAction(tool: "press_key", args: ["key": "cmd+a"]))
        _ = await reg.execute(AgentAction(tool: "click", args: ["x": "100", "y": "200"]))
        _ = await reg.execute(AgentAction(tool: "move_mouse", args: ["x": "1", "y": "2"]))
        _ = await reg.execute(AgentAction(tool: "scroll", args: ["dy": "-3"]))
        _ = await reg.execute(AgentAction(tool: "select_all", args: [:]))
        _ = await reg.execute(AgentAction(tool: "delete_selection", args: [:]))
        let calls = log.all.joined(separator: " ")
        #expect(calls.contains("type:你好"))
        #expect(calls.contains("key:cmd+a"))
        #expect(calls.contains("click:100,200:left"))
        #expect(calls.contains("move:1,2"))
        #expect(calls.contains("scroll:-3"))
    }

    // MARK: - 参数校验

    @Test("非法参数各回各的失败")
    func invalidArgs() async {
        let log = Recorder()
        let reg = registry(log: log)
        let bad: [AgentAction] = [
            AgentAction(tool: "type_text", args: [:]),
            AgentAction(tool: "type_text", args: ["text": ""]),
            AgentAction(tool: "press_key", args: ["key": "not+a+key"]),
            AgentAction(tool: "press_key", args: [:]),
            AgentAction(tool: "click", args: ["x": "abc", "y": "1"]),
            AgentAction(tool: "click", args: ["x": "1", "y": "2", "button": "middle"]),
            AgentAction(tool: "scroll", args: ["dy": "999"]),
            AgentAction(tool: "move_mouse", args: [:]),
        ]
        for action in bad {
            let result = await reg.execute(action)
            #expect(!result.ok, "\(action) 应失败")
        }
        #expect(log.isEmpty)  // 全程没碰发射器
    }

    @Test("无设备控制权限:输入类工具失败且不发事件")
    func noPermission() async {
        let log = Recorder()
        let reg = registry(log: log, canPost: false)
        let result = await reg.execute(AgentAction(tool: "press_key", args: ["key": "enter"]))
        #expect(!result.ok)
        #expect(log.isEmpty)
    }

    // MARK: - KeyChord 解析

    @Test("组合键解析:命名键/字母/数字/修饰/F1-F5")
    func chordParsing() {
        #expect(KeyChord.parse("enter")?.mainKeyCode == 0x24)
        #expect(KeyChord.parse("esc")?.mainKeyCode == 0x35)
        #expect(KeyChord.parse("a")?.mainKeyCode == 0x00)  // kVK_ANSI_A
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
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("vela-apps-\(UUID().uuidString)")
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
}


/// AX 语义定位双工具:假后端覆盖参数校验与兜底指引。
@Suite("AXElementTools")
struct AXElementToolsTests {
    private struct FakeAX: AXElementOperating {
        var elements: [AXElementQuery.ElementInfo] = []
        var activateResult: String?

        func find(role: String?, name: String?, value: String?) async -> [AXElementQuery.ElementInfo] {
            elements.filter { AXElementQuery.matches($0, filter: .init(role: role, name: name, value: value)) }
        }

        func activate(role: String?, name: String?, value: String?) async -> String? {
            activateResult
        }
    }

    private let sample = AXElementQuery.ElementInfo(
        role: "AXButton", title: "搜索", value: "",
        center: CGPoint(x: 100, y: 200), frameText: "90,190 20x20")

    @Test("find_elements:命中清单带序号;无条件拒绝;无命中给指引")
    func findBehavior() async {
        let tool = FindElementsTool(axOperator: FakeAX(elements: [sample]))
        let ok = await tool.execute(AgentAction(tool: "find_elements", args: ["name": "搜"]))
        #expect(ok.ok)
        #expect(ok.detail.contains("Button「搜索」"))

        let noCond = await tool.execute(AgentAction(tool: "find_elements", args: [:]))
        #expect(!noCond.ok)

        let none = await tool.execute(AgentAction(tool: "find_elements", args: ["name": "不存在"]))
        #expect(!none.ok && none.detail.contains("没找到"))
    }

    @Test("click_element:激活成功;激活失败但有坐标兜底指引;无条件拒绝")
    func clickBehavior() async {
        var activated = FakeAX(elements: [sample])
        activated.activateResult = "已点击 Button「搜索」"
        let ok = await ClickElementTool(axOperator: activated).execute(
            AgentAction(tool: "click_element", args: ["name": "搜索"]))
        #expect(ok.ok)

        let notActivatable = FakeAX(elements: [sample])  // activate → nil
        let fallback = await ClickElementTool(axOperator: notActivatable).execute(
            AgentAction(tool: "click_element", args: ["name": "搜索"]))
        #expect(!fallback.ok)
        #expect(fallback.detail.contains("click(100,200)"))  // 给出坐标兜底建议

        let noCond = await ClickElementTool(axOperator: notActivatable).execute(
            AgentAction(tool: "click_element", args: [:]))
        #expect(!noCond.ok)
    }
}
