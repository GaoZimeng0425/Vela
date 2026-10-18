import Foundation
import ShortcutsBridge

/// run_shortcut:执行 macOS 快捷指令(ADR-0009 默认直通;快捷指令内容不可见,
/// 由用户自建,信任其本人)。ShortcutsBridge 的 CLI 封装自带超时。
public struct RunShortcutTool: AgentTool {
    public let name = "run_shortcut"
    public let risk = ToolRisk.safe
    public let description = "运行一条 macOS 快捷指令(Shortcuts.app 里的)"
    public let parameters: [ToolParam] = [
        ToolParam(type: "string", name: "name", description: "快捷指令名(必须精确)"),
        ToolParam(type: "string", name: "input", description: "可选输入文本", required: false),
    ]

    private let runner: any ShortcutsRunning

    public init(runner: any ShortcutsRunning = CLIShortcutsRunner()) {
        self.runner = runner
    }

    public func execute(_ action: AgentAction) async -> ToolResult {
        guard let shortcut = action.args["name"]?.trimmingCharacters(in: .whitespaces), !shortcut.isEmpty else {
            return .failure("run_shortcut 缺少快捷指令名")
        }
        let input = action.args["input"]?.isEmpty == true ? nil : action.args["input"]
        do {
            let output = try await runner.run(name: shortcut, input: input)
            let brief = output.isEmpty ? "" : ":\(String(output.prefix(80)))"
            return .success("已运行「\(shortcut)」\(brief)")
        } catch let error as ShortcutsError {
            return .failure("「\(shortcut)」失败:\(error.description)")
        } catch {
            return .failure("「\(shortcut)」失败:\(error.localizedDescription)")
        }
    }
}
