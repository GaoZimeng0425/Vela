import Foundation
import AgentCore
import ShortcutsBridge

/// run_shortcut:执行 macOS 快捷指令(门控规则 3 放行后执行;快捷指令内容不可见,
/// 由用户自建,信任其本人)。ShortcutsBridge 有界运行:超时或会话被打断即终止子进程(工单 20)。
public struct RunShortcutTool: AgentTool {
    /// 可打断:会话取消要传进来,才能终止卡住的 `shortcuts` 子进程
    public let interruptible = true
    public let name = "run_shortcut"
    public let description = "运行一条 macOS 快捷指令(Shortcuts.app 里的)"
    public let parameters: [ToolParam] = [
        ToolParam(type: "string", name: "name", description: "快捷指令名(必须精确)"),
        ToolParam(type: "string", name: "input", description: "可选输入文本", required: false),
    ]

    private let runner: any ShortcutsRunning

    public init(runner: any ShortcutsRunning = CLIShortcutsRunner()) {
        self.runner = runner
    }

    public func execute(_ call: ToolCall) async -> ToolResult {
        guard let shortcut = call.string("name")?.trimmingCharacters(in: .whitespaces), !shortcut.isEmpty else {
            return .failure("run_shortcut 缺少快捷指令名")
        }
        let input = call.string("input")?.isEmpty == true ? nil : call.string("input")
        do {
            let output = try await runner.run(name: shortcut, input: input)
            let brief = output.isEmpty ? "" : ":\(String(output.prefix(80)))"
            return .success("已运行「\(shortcut)」\(brief)")
        } catch let error as ShortcutsError {
            return .failure("「\(shortcut)」失败:\(error.description)")
        } catch is CancellationError {
            return .failure("「\(shortcut)」已被打断,已终止")
        } catch {
            return .failure("「\(shortcut)」失败:\(error.localizedDescription)")
        }
    }
}
