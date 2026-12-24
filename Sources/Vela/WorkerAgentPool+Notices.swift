import AgentCore
import EventCore
import Foundation
import MCPServer
import Session
import SessionCore

/// 干活 Agent 捎话给别人(ADR-0043)
extension WorkerAgentPool {
    /// 同一件任务连续被别的任务的捎话叫起来这么多次、中间没有主 Agent 或用户的话,就不再送:
    /// 认的是两个 agent 来回叫醒的空转,不是步数上限
    static let peerRevivalLimit = 10

    /// 给运行器挂上捎话工具;配置里写了工具名单又没写它的不给(ADR-0037)
    func equip(_ runner: WorkerAgentRunner) {
        guard runner.profile.toolNames?.contains(AgentNotice.toolName) != false else { return }
        runner.extraTools = { [weak self] taskID, base in
            CombinedTools([base, PeerNoticeTool { [weak self] target, text in
                await self?.notify(from: taskID, to: target, text: text) ?? .failure("现在发不了事件")
            }])
        }
    }

    /// 正在跑的任务 `sender` 给 `target`(任务号或 main)捎话
    func notify(from sender: String, to target: String, text: String) async -> ToolResult {
        guard let handle = dispatchHandle(of: sender) else { return .failure("现在发不了事件(这一次运行已经结束)") }
        guard target != sender else { return .failure("不能给自己捎话") }
        if target == AgentProfile.mainID {
            return await AgentNotice.send(by: sender, to: target, kind: target, text: text, handle: handle, done: "已捎话给主 Agent")
        }
        guard let kind = kind(of: target) else { return .failure("没有任务 \(target)") }
        // 停掉的只回给发的一方;空转的还要告诉主 Agent
        if let reason = peerHaltRefusal(target) { return .failure("没有发出去:\(reason)") }
        if let reason = peerRevivalRefusal(target) {
            emitUndelivered(target, handle: handle, of: .notice, reason: reason, by: sender)
            return .failure("没有发出去:\(reason)")
        }
        return await AgentNotice.send(by: sender, to: target, kind: kind, text: text, handle: handle,
                                      done: "已捎话给任务 \(target)(接不上的话会告诉主 Agent)")
    }

    /// 用户说话了:各任务从头数
    func resetPeerStreaks() {
        peerStreaks = [:]
    }

    /// 停掉的、重启时断了的,别的任务叫不起来(停止要算数);在排队、在跑、正在接上的不算
    func peerHaltRefusal(_ taskID: String) -> String? {
        guard !isActive(taskID), let halt = lastEnd(of: taskID)?.halt else { return nil }
        let how = halt == .stopped ? "这件被停掉了" : "这件在 Vela 重启时断了"
        return "任务 \(taskID):\(how),要接着做得由用户或主 Agent 来说"
    }

    /// 不该再为别的任务的捎话叫醒它时,原因;它在排队、在跑的不算叫醒
    func peerRevivalRefusal(_ taskID: String) -> String? {
        guard !isActive(taskID), peerStreaks[taskID, default: 0] >= Self.peerRevivalLimit else { return nil }
        return "任务 \(taskID) 已经连续 \(Self.peerRevivalLimit) 次被别的任务的捎话叫起来、中间没有主 Agent 或用户的话,"
            + "这一句不送(像在来回叫醒)"
    }

    /// 系统插话的写法与主 Agent 同一个格式(`MainAgentInput.systemNotice`);干活 Agent 的账上,插队格里的都是插话
    static func systemProblemMessage(_ problem: MCPProblem) -> UserMessage {
        UserMessage(id: "system-\(UUID().uuidString.prefix(8))",
                    content: [.text(TextBlock(text: MainAgentInput.systemNotice(
                        title: "MCP server「\(problem.server)」", text: problem.agentNotice)))],
                    source: .user)
    }
}
