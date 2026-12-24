import AgentCore

/// 哪些调用会用到屏幕(全机同一时刻只归一个 Agent 用):键鼠动作、切应用、看屏与查控件,以及会动界面的脚本与快捷指令。
/// 读图片文件、查应用清单、普通命令不算。挂上来的 MCP 工具认不出动不动界面,不算
public enum ScreenTools {
    static let names: Set<String> = [
        "click", "type_text", "press_key", "scroll", "open_app", "quit_app", "run_shortcut", "look", "find_control",
    ]

    public static func drivesScreen(_ call: ToolCall) -> Bool {
        if names.contains(call.name) { return true }
        guard call.name == "run_script", let command = ScriptCommand.text(of: call) else { return false }
        return RunScriptTool.drivesUI(command)
    }
}
