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

    /// 给运行器挂上派活、捎话与停止;配置里写了工具名单又没写的不给(ADR-0037)
    /// 外部 agent 用它自己的工具,没有可挂的
    func equip(_ runner: any WorkerRunning) {
        guard let runner = runner as? WorkerAgentRunner else { return }
        let allowed = runner.profile.toolNames
        let profile = runner.profile
        runner.stepNotes = { [weak self] taskID in await self?.plugins?.notes(for: .task(taskID)) ?? [] }
        runner.pluginRoster = { [weak self] in self?.plugins?.roster(for: profile, among: []) }
        runner.identities = { [weak self] in self?.dispatchKinds() ?? [] }
        runner.extraTools = { [weak self] taskID, given in
            let base = self?.plugins?.tools(
                for: profile, local: given, caller: .task(taskID),
                // 在等的任务也算没收工
                handle: { self?.dispatchHandle(of: taskID) ?? self?.suspended[taskID]?.dispatch },
                asked: { number, waiting in
                    if waiting {
                        self?.delegations.questions[taskID, default: []].insert(number)
                    } else {
                        self?.dropQuestion(number, of: taskID)
                    }
                }) ?? given
            let tool = WorkerDispatchTool(kinds: self?.dispatchKinds() ?? [], allowed: allowed) { [weak self] call in
                await self?.perform(call, by: taskID) ?? .failure("现在发不了事件")
            }
            return tool.specs.isEmpty ? base : CombinedTools([base, tool])
        }
    }

    /// 一次派活 / 捎话 / 停止的工具调用,参数读法同主 Agent
    func perform(_ call: ToolCall, by sender: String) async -> ToolResult {
        let text = { (key: String) in MainAgentTools.text(call.arguments, key) }
        let target = text("task_id")
        if let target, !TaskDispatchReceipt.isWellFormedTaskID(target) { return .failure("任务号「\(target)」写法不对") }
        if call.name == MainAgentTools.stopToolName {
            guard let target else { return .failure("缺 task_id") }
            return await stopTask(from: sender, target: target)
        }
        guard let target else { return await dispatch(from: sender, kind: text("kind"), instruction: text("instruction"), folder: text(ExternalFolder.key)) }
        guard text("kind") == nil, text("instruction") == nil, text(ExternalFolder.key) == nil else {
            return .failure("参数冲突:捎话只填 task_id 与 notice;派新活才填 kind、instruction 与 folder")
        }
        guard let notice = text("notice") else { return .failure("捎话要带 notice(要带的话)") }
        return await notify(from: sender, to: target, text: notice)
    }

    /// 正在跑的任务 `sender` 给 `target`(任务号或 main)捎话
    func notify(from sender: String, to target: String, text: String) async -> ToolResult {
        guard let handle = dispatchHandle(of: sender) else { return .failure("现在发不了事件(这一次运行已经结束)") }
        guard target != sender else { return .failure("不能给自己捎话") }
        if target == AgentProfile.mainID {
            if let refusal = repeatRefusal(sender, "话:\(target)\n\(text)") { return .failure(refusal) }
            return await AgentNotice.send(by: sender, to: target, kind: target, text: text, handle: handle, done: "已捎话给主 Agent")
        }
        guard let kind = kind(of: target) ?? delegations.unarrivedKinds[target] else { return .failure("没有任务 \(target)") }
        // 停掉的只回给发的一方;空转的还要告诉主 Agent
        if let reason = peerHaltRefusal(target) { return .failure("没有发出去:\(reason)") }
        if let reason = peerRevivalRefusal(target) {
            emitUndelivered(target, handle: handle, of: .notice, reason: reason, by: sender)
            return .failure("没有发出去:\(reason)")
        }
        if let refusal = repeatRefusal(sender, "话:\(target)\n\(text)") { return .failure(refusal) }
        // 捎给下级的:送到之前也算「还没回来」(它做完了的,送到了才开下一轮)
        let toChild = delegations.parents[target] == sender
        // 别的任务发的另记一份:停止时要算上,派活方在等几件不算
        if toChild {
            delegations.noticesInTransit[target, default: 0] += 1
        } else {
            delegations.peerNoticesInTransit[target, default: 0] += 1
        }
        let result = await AgentNotice.send(by: sender, to: target, kind: kind, text: text, handle: handle,
                                            done: "已捎话给任务 \(target)(接不上的话会告诉主 Agent)",
                                            beforeEmit: beforeNoticeEmit)
        if !result.ok { noticeArrived(target, from: sender) }
        return result
    }

    /// `sender` 捎给它的那句到了(或没发成)
    func noticeArrived(_ taskID: String, from sender: String) {
        guard sender != AgentProfile.mainID else { return }
        guard delegations.parents[taskID] == sender else {
            let left = delegations.peerNoticesInTransit[taskID, default: 0] - 1
            delegations.peerNoticesInTransit[taskID] = left > 0 ? left : nil
            return
        }
        let left = delegations.noticesInTransit[taskID, default: 0] - 1
        delegations.noticesInTransit[taskID] = left > 0 ? left : nil
        resumeStranded()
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
