import AgentCore
import CoreGraphics
import Foundation
import ScreenContext
import Testing
@testable import CommonTools

/// 票 D(工具面批)Tools 侧:find_control 渲染 / open_app 就绪等待 / 前台轮询有界。
@Suite("工具面批 D:工具", .timeLimit(.minutes(5)))
struct ToolBatchToolTests {
    // MARK: - D1 find_control

    private static func hit(_ ref: String, _ role: String, _ label: String, value: String = "") -> AXSnapshot.Element {
        AXSnapshot.Element(ref: ref, role: role, label: label, value: value,
                           frame: CGRect(x: 10, y: 20, width: 100, height: 30), focused: false, isTextInput: false)
    }

    @Test("find_control:命中渲染 [eN] + 角色短名 + 标签/值;换行折平(屏幕内容伪造不了结构)")
    func findControlRenders() async {
        let tool = FindControlTool { query in
            query == "发送"
                ? ControlSearch(elements: [Self.hit("e9", "AXButton", "发送"), Self.hit("e10", "AXTextField", "收件人", value: "张\n三")], truncated: false)
                : ControlSearch(elements: [], truncated: false)
        }
        let result = await tool.execute(ToolCall(name: "find_control", args: ["query": "发送"]))
        #expect(result.ok)
        #expect(result.detail.contains("[e9] button「发送」"))
        #expect(result.detail.contains("[e10] textfield「收件人」=「张 三」"))
        #expect(!result.detail.contains("\n张")) // 值里的换行已折平

        let none = await tool.execute(ToolCall(name: "find_control", args: ["query": "别的"]))
        #expect(none.ok)
        #expect(none.detail.contains("没搜到"))
        #expect(none.detail.contains("换个关键词"))

        let missing = await tool.execute(ToolCall(name: "find_control", args: [:]))
        #expect(!missing.ok)
    }

    @Test("find_control:截断如实标注「可能不止」;✓ 选中与 [可press] 与 [eN] 表同款")
    func findControlTruncationAndStates() async {
        let selected = AXSnapshot.Element(
            ref: "e2", role: "AXTab", label: "高级", value: "",
            frame: CGRect(x: 1, y: 2, width: 40, height: 20), focused: false,
            isTextInput: false, selected: true)
        let pressable = AXSnapshot.Element(
            ref: "e3", role: "AXGroup", label: "卡片", value: "",
            frame: CGRect(x: 1, y: 2, width: 40, height: 20), focused: false,
            isTextInput: false, pressable: true)
        let tool = FindControlTool { _ in
            ControlSearch(elements: [selected, pressable], truncated: true)
        }
        let result = await tool.execute(ToolCall(name: "find_control", args: ["query": "设置"]))
        #expect(result.detail.contains("✓ [e2] tab「高级」"))
        #expect(result.detail.contains("[e3] group「卡片」 [可press]"))
        #expect(result.detail.contains("可能不止这些"))
    }

    @Test("ToolRegistry:注入 finder 才注册 find_control(评审 P2-8)")
    func registryRegistersFinder() {
        let full = ToolRegistry(finder: { _ in ControlSearch(elements: [], truncated: false) })
        #expect(full.names.contains("find_control"))
        let without = ToolRegistry()
        #expect(!without.names.contains("find_control"))
    }

    // MARK: - D4 open_app 就绪等待

    @Test("open_app:就绪等待三档如实回报(ready/stillLaunching/识别不出),启动失败照旧 rejected")
    func openAppReadinessOutcomes() async {
        let ready = OpenAppTool(readiness: { _, _ in .ready }, launch: { _, _ in .opened(appPath: nil) })
        let r = await ready.execute(ToolCall(name: "open_app", args: ["name": "备忘录"]))
        #expect(r.effect == .delivered && r.detail.contains("已就绪"))

        let slow = OpenAppTool(readiness: { _, _ in .stillLaunching }, launch: { _, _ in .opened(appPath: nil) })
        let s = await slow.execute(ToolCall(name: "open_app", args: ["name": "备忘录"]))
        #expect(s.effect == .delivered && s.detail.contains("还在启动"))

        let unknown = OpenAppTool(readiness: { _, _ in nil }, launch: { _, _ in .opened(appPath: nil) })
        let u = await unknown.execute(ToolCall(name: "open_app", args: ["name": "备忘录"]))
        #expect(u.effect == .delivered && u.detail == "已打开 备忘录(在后台打开,没有带到前面)")

        let failed = OpenAppTool(readiness: { _, _ in .ready }, launch: { _, _ in .notFound })
        let f = await failed.execute(ToolCall(name: "open_app", args: ["name": "不存在的应用"]))
        #expect(f.effect == .rejected)
    }

    // MARK: - D2 前台轮询有界

    @Test("awaitFrontmost:等不到也在超时内返回(不挂流水线)")
    func awaitFrontmostBounded() async {
        // 能返回即有界(挂住由套件时限判失败);返回快慢是墙钟比较,只在 VELA_PERF_TESTS=1 时查
        let started = ContinuousClock.now
        await TypeTextTool.awaitFrontmost(pid: -1, timeout: .milliseconds(150))
        if ProcessInfo.processInfo.environment["VELA_PERF_TESTS"] == "1" {
            #expect(ContinuousClock.now - started < .milliseconds(1500))
        }
    }
}
