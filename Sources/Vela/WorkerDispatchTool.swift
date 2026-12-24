import AgentCore
import Session

/// 干活 Agent 手里的派活与停止(ADR-0044):工具定义与主 Agent 是同一份,能派的种类也是同一份;
/// 带 task_id 的是捎话(ADR-0043)。做事的是任务池(它知道这件任务的句柄)
struct WorkerDispatchTool: ToolExecuting {
    let specs: [ToolSpec]
    let run: @Sendable (_ call: ToolCall) async -> ToolResult

    /// `allowed`:profile 的工具名单,nil = 都给
    init(kinds: [(id: String, summary: String)], allowed: Set<String>?, run: @escaping @Sendable (ToolCall) async -> ToolResult) {
        let names = [TaskDispatchReceipt.toolName, MainAgentTools.stopToolName].filter { allowed?.contains($0) != false }
        specs = MainAgentTools.specs(kinds: kinds).filter { names.contains($0.name) }
        self.run = run
    }

    func execute(_ call: ToolCall) async throws -> ToolResult { await run(call) }
}
