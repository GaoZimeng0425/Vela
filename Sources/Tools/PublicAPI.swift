import Foundation
import ShortcutsBridge

// MARK: - 基本值类型

/// 待执行动作(大脑决策的执行投影)。
public struct AgentAction: Sendable, Equatable {
    public let tool: String
    public let args: [String: String]

    public init(tool: String, args: [String: String]) {
        self.tool = tool
        self.args = args
    }
}

/// 工具执行结果(detail 纯文本 ≤2K,回喂大脑;ADR-0010)。
public struct ToolResult: Sendable, Equatable {
    public let ok: Bool
    /// 人话结果(面板播报 + 回喂大脑)
    public let detail: String

    public init(ok: Bool, detail: String) {
        self.ok = ok
        self.detail = detail
    }

    public static func success(_ detail: String) -> ToolResult { ToolResult(ok: true, detail: detail) }
    public static func failure(_ detail: String) -> ToolResult { ToolResult(ok: false, detail: detail) }
}

// MARK: - 工具协议(ADR-0010)

/// 工具静态风险标识:喂 ADR-0009 门控做兜底(规则表优先)。
public enum ToolRisk: Sendable, Equatable {
    case safe
    case confirm
}

/// 一个本地工具。`promptSpec` 是喂大脑系统提示词的说明书(单一事实源,
/// 注册表汇总成目录文案)。
public protocol AgentTool: Sendable {
    var name: String { get }
    var risk: ToolRisk { get }
    /// 形如 `type_text: 输入文本。args:{"text":"要打的字"}` 的单行说明
    var promptSpec: String { get }
    /// 校验并执行;目录外参数返回 failure,绝不抛错(编排层好处理)。
    func execute(_ action: AgentAction) async -> ToolResult
}

// MARK: - 注册表

/// 工具注册表(ADR-0010 九件套 + run_shortcut 桥):汇总 promptSpec 成目录、按名字分发执行。
/// 输入合成类工具共用 CGEvent 发射器;打字注入器经协议注入(依赖留在组装层)。
public struct ToolRegistry: ToolExecuting {
    private let tools: [String: any AgentTool]

    /// 目录文案(喂 Brain 系统提示词;单一事实源,不再手写 ToolCatalog)。
    public var catalogDescription: String {
        tools
            .sorted { $0.key < $1.key }
            .map { $0.value.promptSpec }
            .joined(separator: "\n")
    }

    public init(tools: [any AgentTool]) {
        self.tools = Dictionary(uniqueKeysWithValues: tools.map { ($0.name, $0) })
    }

    /// 全家桶(真机装配入口):九件套 + run_shortcut;打字器/快捷指令可注入(单测给假)。
    public init(
        typing: TextTyping = RealKeyboardTyping(),
        poster: EventSynthesizing = CGEventPoster(),
        shortcuts: any ShortcutsRunning = CLIShortcutsRunner()
    ) {
        let all: [any AgentTool] = [
            OpenAppTool(),
            TypeTextTool(typing: typing),
            PressKeyTool(poster: poster),
            ClickTool(poster: poster),
            MoveMouseTool(poster: poster),
            ScrollTool(poster: poster),
            SelectAllTool(poster: poster),
            DeleteSelectionTool(poster: poster),
            ReadWindowTextTool(),
            RunShortcutTool(runner: shortcuts),
        ]
        self.init(tools: all)
    }

    public func execute(_ action: AgentAction) async -> ToolResult {
        guard let tool = tools[action.tool] else {
            return .failure("未知工具:\(action.tool)(目录:\(tools.keys.sorted().joined(separator: ",")))")
        }
        return await tool.execute(action)
    }

    /// 已注册工具名(诊断/测试)。
    public var names: [String] { tools.keys.sorted() }
}

/// 门控询问用:该动作要不要过规则表(AgentFlow 调;实现独立于注册表)。
public protocol ToolExecuting: Sendable {
    func execute(_ action: AgentAction) async -> ToolResult
}

// MARK: - 便利(测试/兼容旧调用)

extension ToolResult: CustomStringConvertible {
    public var description: String { "ToolResult(\(ok ? "ok" : "fail"): \(detail))" }
}
