import Foundation
import Testing
import AgentCore
import ScreenContext
@testable import CommonTools

/// 状态块回执(状态块 v1):list_apps / open_app 的回执写入 <vela:ctx>。
@Suite("状态块工具回执", .timeLimit(.minutes(1)))
struct ContextNotingTests {
    struct FakeCatalog: AppCataloging {
        func installedApps() async -> [InstalledApp] { [] }
        func runningApps() async -> [RunningApp] {
            [
                RunningApp(pid: 1, name: "ZCode", aliases: ["zcode"], isActive: true),
                RunningApp(pid: 2, name: "微信", aliases: ["wechat"], isActive: false),
            ]
        }
        func quit(_ app: RunningApp) async -> QuitOutcome { .notSent }
    }

    @Test("list_apps:运行中应用名进状态块(这场不必再列)")
    func listAppsNotes() async {
        let state = ContextState()
        _ = await ListAppsTool(catalog: FakeCatalog(), context: state)
            .execute(ToolCall(id: "", name: "list_apps"))
        let rendered = await state.render()
        #expect(rendered.contains(#""apps""#))
        #expect(rendered.contains("ZCode"))
        #expect(rendered.contains("微信"))
    }

    @Test("list_apps 无状态块注入时照常工作(回执可选)")
    func listAppsOptional() async {
        let result = await ListAppsTool(catalog: FakeCatalog()).execute(ToolCall(id: "", name: "list_apps"))
        #expect(result.ok)
    }

    @Test("open_app:成功打开的应用名进状态块;找不到不记")
    func openAppNotes() async {
        let state = ContextState()
        let opened = OpenAppTool(readiness: { _, _ in .ready }, launch: { _ in .opened(appPath: nil) }, context: state)
        _ = await opened.execute(ToolCall(id: "", name: "open_app", args: ["name": "ZCode"]))
        let rendered = await state.render()
        #expect(rendered.contains("ZCode"))

        let missed = OpenAppTool(readiness: { _, _ in nil }, launch: { _ in .notFound }, context: state)
        _ = await missed.execute(ToolCall(id: "", name: "open_app", args: ["name": "不存在的应用"]))
        let after = await state.render()
        #expect(!after.contains("不存在的应用"))
    }

    @Test("find_control:命中 ref 带标签与来源进状态块,换行清洗")
    func findControlNotes() async {
        let hit = AXSnapshot.Element(ref: "e9", role: "button", label: "多行\n标签",
                                     value: "", frame: .zero, focused: false, isTextInput: false)
        let search = ControlSearch(elements: [hit], truncated: false)
        let state = ContextState()
        _ = await FindControlTool(find: { _ in search }, context: state)
            .execute(ToolCall(id: "", name: "find_control", args: ["query": "标签"]))
        let rendered = await state.render()
        #expect(rendered.contains("e9"))
        #expect(rendered.contains("多行 标签"))            // 回执处换行→空格
        #expect(rendered.contains(#""source":"标签""#))   // 来源=搜索词
    }
}
