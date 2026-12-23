import AgentCore
import Foundation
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
    /// 快捷指令常对前台应用动手(按键、取选区):前台是 Vela(对话窗口)时先切到目标应用
    private let foreground: ForegroundGuard

    public init(runner: any ShortcutsRunning = CLIShortcutsRunner(), foreground: ForegroundGuard = .inactive) {
        self.runner = runner
        self.foreground = foreground
    }

    public func execute(_ call: ToolCall) async -> ToolResult {
        guard let shortcut = call.string("name")?.trimmingCharacters(in: .whitespaces), !shortcut.isEmpty else {
            return .failure("run_shortcut 缺少快捷指令名")
        }
        let input = call.string("input")?.isEmpty == true ? nil : call.string("input")
        if let refusal = await foreground.prepare() { return refusal }
        do {
            let output = try await runner.run(name: shortcut, input: input)
            let brief = output.isEmpty ? "" : ":\(String(output.prefix(80)))"
            // 快捷指令跑完带回输出 → confirmed
            return ToolResult(effect: .confirmed, detail: "已运行「\(shortcut)」\(brief)")
        } catch let error as ShortcutsError {
            // timedOut = 跑了一段被杀;runFailed 混装「启动失败」与「退出码非 0」
            // (后者已投递执行过)→ 一律保守 uncertain,禁盲重试;照旧报失败。
            // 与 run_script 的同类情形同映射(评审 P1-1)。
            return ToolResult(ok: false, detail: "「\(shortcut)」失败:\(error.description)", effect: .uncertain)
        } catch is CancellationError {
            // 打断前快捷指令在跑:效果未知 → uncertain(照旧报失败)
            return ToolResult(ok: false, detail: "「\(shortcut)」已被打断,已终止", effect: .uncertain)
        } catch {
            return ToolResult(effect: .rejected, detail: "「\(shortcut)」失败:\(error.localizedDescription)")
        }
    }
}
