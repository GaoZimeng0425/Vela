import AgentCore
import Foundation
import Session
import Testing
import TestTempRoot
@testable import Vela

/// 主 Agent 给做完的任务捎话 → 原任务接着做,结果带轮次交回
@MainActor
@Suite("主 Agent 让原任务接着做", .timeLimit(.minutes(5)))
struct TaskResumeMainTests {
    typealias Model = WorkerAgentPoolTests.Model

    @Test("结果叫醒主 Agent,它给同一个任务号捎话:不新开任务,第二轮的结果写明第几轮")
    func continuesSameTask() async throws {
        let base = MainAgentNodeTests()
        let say = WorkerAgentPoolTests.say
        let mainModel = Model([MainAgentNodeTests.dispatch("desktop", "建备忘录"), say("派了"),
                               MainAgentNodeTests.call("dispatch_task", ["task_id": "t-1", "notice": "换个标题"]),
                               say("让它接着改"), say("改好了")])
        let root = TestTempRoot.url.appendingPathComponent("task-resume-main-\(UUID().uuidString)")
        let rig = await base.makeRig(main: mainModel, worker: Model([say("建好了"), say("标题换了")]),
                                     workerSessions: try AgentSessions(root: root, warnings: { _ in }))
        await base.type(rig.hub, "建备忘录")
        try await rig.until { mainModel.requests.count == 5 }
        await rig.main.settle()
        #expect(rig.board.allCards.map(\.taskID) == ["t-1"])
        #expect(rig.board.card(taskID: "t-1")?.round == 2)
        let last = mainModel.requests[4].items.compactMap { item -> String? in if case .user(let text) = item { text } else { nil } }.last
        #expect(last?.hasPrefix("〔任务结果 · 任务 t-1 第 2 轮 完成〕") == true, "\(last ?? "")")
    }
}
