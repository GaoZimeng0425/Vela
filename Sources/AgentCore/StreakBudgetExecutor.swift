import Foundation

/// 连环同类调用预算(装饰器,套在注册表/门控外层):同一工具**不夹杂其他工具**地
/// 连续调用超过预算时,超额的调用不执行,返回指路式「未执行」结果——
/// 与循环里「一步只做一个会改屏幕的动作」(`CallRule`)同款强制模式:物理拦截 + 拦截语即指引。
/// 任何其他工具的调用都会重置计数(「看→动→看」的合法节奏不受影响)。
///
/// 起因(2026-11-09 会话实测):打字后模型连开 4 次 look 核实(每次=一次视觉
/// 模型调用,7-16s),纯浪费约 60s;AX 观察看不到自绘控件内容时,look 一次确认
/// 合理、连环空转不合理。提示词只说「观察里没有的才 look」拦不住——上强制。
public actor StreakBudgetExecutor: ToolExecuting {
    public nonisolated let specs: [ToolSpec]
    private let inner: any ToolExecuting
    /// 工具名 → 连续调用上限(不在表内的工具不限;换任何别的工具都会重置计数)。
    private let budgets: [String: Int]
    private var lastTool: String?
    private var streak = 0

    public init(inner: any ToolExecuting, budgets: [String: Int]) {
        self.specs = inner.specs
        self.inner = inner
        self.budgets = budgets
    }

    public func execute(_ call: ToolCall) async throws -> ToolResult {
        if call.name != lastTool {
            lastTool = call.name
            streak = 1
        } else {
            streak += 1
        }
        guard let limit = budgets[call.name] else { return try await inner.execute(call) }
        guard streak <= limit else {
            return ToolResult(effect: .refused, detail: Self.refusal(call.name, limit: limit))
        }
        return try await inner.execute(call)
    }

    /// 拦截语:写明唯一走得通的出路(被拦的调用也计入连击,原样再发照样被拦)。
    /// 2026-12-16 改:原句「基于已有信息决定下一步,或直接收口」是为「信息已有、反复核实」写的;
    /// 信息根本没有时两条路都走不通,模型只会换问法重发(实测连撞 4 场 30 步墙)
    static func refusal(_ tool: String, limit: Int) -> String {
        "未执行:\(tool) 已连续调用 \(limit) 次,同样的调用再发还是会被拦。"
            + "要再看一眼,先做一个别的动作(比如打开或切到目标应用、find_control)再 \(tool);"
            + "拿不到需要的信息就收口,写明缺什么。"
    }
}
