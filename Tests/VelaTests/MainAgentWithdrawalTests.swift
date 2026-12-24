import EventCore
import Testing
import TestWaits
@testable import AgentCore
@testable import Session
@testable import TaskBoard
@testable import Vela

/// 主 Agent 的工具之外再加一个执行类的 `run_script`(只认调用、不真跑)
struct WithShell: ToolExecuting {
    let base: any ToolExecuting
    var specs: [ToolSpec] { base.specs + [ToolSpec(name: "run_script", description: "run_script", parameters: [])] }
    func execute(_ call: ToolCall) async throws -> ToolResult {
        call.name == "run_script" ? .success("跑完了") : try await base.execute(call)
    }
}

extension MainAgentNodeTests {
    @Test("停在卡上时用户说「别弄了」:同一步里排在后面的派活不执行,看板没有新卡,这一轮继续读到新话")
    func dispatchSkippedAfterWithdrawal() async throws {
        let both = AssistantMessage(text: "", calls: [
            ToolCall(id: "s", name: "run_script", args: ["command": "git status"]),
            ToolCall(id: "d", name: TaskDispatchReceipt.toolName, args: ["kind": "desktop", "instruction": "整理桌面"]),
        ])
        let mainModel = Model([both, WorkerAgentPoolTests.say("好,不弄了")])
        let approvals = TaskCardApprover()
        let rig = await makeRig(main: mainModel, worker: Model([WorkerAgentPoolTests.say("好了")]), mainApprovals: approvals)
        await type(rig.hub, "整理一下")
        #expect(await TestWaits.untilOnMain { !approvals.pending.isEmpty })
        await type(rig.hub, "别弄了")
        try await rig.until { mainModel.requests.count == 2 }
        await rig.main.settle()
        #expect(rig.board.card(taskID: "t-1") == nil)
        #expect(String(describing: mainModel.requests[1].items).contains("别弄了"))
    }
}
