import AgentCore
import ScreenContext
import Testing
@testable import CommonTools

@Suite("哪些调用用到屏幕")
struct ScreenToolsTests {
    private func call(_ name: String, _ args: [String: String] = [:]) -> ToolCall {
        ToolCall(id: "c", name: name, args: args)
    }

    @Test("清单里的名字都是真工具")
    func namesExist() {
        let all = Set(ToolRegistry(vision: nil, finder: { _ in ControlSearch(elements: [], truncated: false) }).names)
        #expect(ScreenTools.names.subtracting(all) == ["look"]) // look 要给了视觉模型才有
    }

    @Test("动界面的脚本算,普通命令、读图、查应用不算")
    func scripts() {
        #expect(ScreenTools.drivesScreen(call("run_script", ["command": "osascript -e 'beep'"])))
        #expect(!ScreenTools.drivesScreen(call("run_script", ["command": "ls ~/Desktop"])))
        #expect(!ScreenTools.drivesScreen(call("list_apps")))
        #expect(!ScreenTools.drivesScreen(call("read_image")))
        #expect(ScreenTools.drivesScreen(call("find_control")))
    }
}
