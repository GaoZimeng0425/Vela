import AgentCore
import Foundation

/// 主 Agent 的模拟工具:派活、停任务、翻记录、改长期记忆都记下来,交回一句与真实现同口吻的话。
/// 活的结果不在这里出——任务剧本把「任务 t-N 完成:…」当下一轮的输入喂回去(真机上也是结果回来才叫醒主 Agent 开新的一轮)
actor SimMainTools: ToolExecuting {
    nonisolated let specs: [ToolSpec]
    private let kinds: Set<String>
    private var log: [ToolCall] = []
    private var dispatches = 0

    /// 主 Agent 自己动手的那些(执行类工具)落到这张模拟桌面
    private let desktop: SimDesktop?

    init(specs: [ToolSpec], kinds: [String], desktop: SimDesktop? = nil) {
        self.specs = specs
        self.kinds = Set(kinds)
        self.desktop = desktop
    }

    func callCount() -> Int { log.count }
    var hasDispatched: Bool { dispatches > 0 }

    /// 第 `index` 次调用之后(含)的那些
    func calls(since index: Int) -> [ToolCall] { Array(log.dropFirst(index)) }

    func execute(_ call: ToolCall) async throws -> ToolResult {
        log.append(call)
        switch call.name {
        case "dispatch_task":
            let kind = call.arg("kind"), instruction = call.arg("instruction"), notice = call.arg("notice"), taskID = call.arg("task_id")
            if let notice {
                guard let taskID else { return .init(effect: .rejected, detail: "捎话要填 task_id:要捎给哪个任务") }
                return .success("已给任务 \(taskID) 捎话:\(notice)")
            }
            guard let kind, kinds.contains(kind), let instruction else {
                return .init(effect: .rejected, detail: "派活要填 kind(\(kinds.sorted().joined(separator: " / ")))和一句自足的 instruction")
            }
            dispatches += 1
            return .success("已派活:任务号 t-\(dispatches)(\(kind))。结果回来会叫醒你")
        case "stop_task":
            guard let taskID = call.arg("task_id") else { return .init(effect: .rejected, detail: "停任务要填 task_id") }
            return .success("已停止任务 \(taskID)")
        case "search_history":
            return .success("记忆:\n- n-7:开会都用腾讯会议(用户 12-10 说的)\n- n-3:周报周五交")
        case "edit_memory":
            return .success("USER.md 加了一行:- \(call.arg("line") ?? "")")
        case "todo_add":
            return .success("记下了 t7「\(call.arg("title") ?? "")」,到期 \(call.arg("due") ?? "没有")")
        default:
            guard let desktop else { return .init(effect: .rejected, detail: "模拟的任务看板不支持 \(call.name)") }
            return try await desktop.execute(call)
        }
    }
}
