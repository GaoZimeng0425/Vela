import AgentCore
import SessionCore

/// 任务池手里的一种干活 Agent:怎么跑一轮、怎么捎话、接不接得上。
/// 两种实现:Vela 自己的(`WorkerAgentRunner`)、外部编码 agent(`ExternalAgentRunner`,ADR-0072)
@MainActor
public protocol WorkerRunning: AnyObject {
    var profile: AgentProfile { get }
    /// 各场对话的同意记忆(任务池派活时绑)
    var conversations: ConversationBook { get }
    /// 跑一轮;停止 = 取消跑它的那个任务
    func run(_ task: WorkerTask, notices: [UserMessage], progress: @escaping @MainActor (WorkerTaskProgress) -> Void) async -> WorkerTaskResult
    /// 给正在跑的那次捎一句;没在跑、已经在收尾返回 false
    func steer(taskID: String, _ message: UserMessage) -> Bool
    /// 这场会话接得上
    func canResume(_ sessionID: String, taskID: String) async -> Bool
}
