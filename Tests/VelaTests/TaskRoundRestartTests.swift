import EventCore
import Foundation
import Testing
@testable import Session
@testable import Vela

/// 「没跑完」按轮判断:第二轮中途进程没了也要补失败(ADR-0024 4.6 第 6 条)
@Suite("接着做的那一轮没跑完", .timeLimit(.minutes(1)))
struct TaskRoundRestartTests {
    private func store(_ events: [(String, String, [String: JSON], String)]) async throws -> EventStore {
        let store = EventStore.inMemory()
        let hub = EventHub(store: store, routes: BuiltinRoutes.table)
        for (index, (type, taskID, body, source)) in events.enumerated() {
            let received = await hub.receive(SourceEvent(id: "\(index)", type: type, subject: taskID, summary: type, body: .object(body)),
                                             from: source)
            #expect(received != nil, "\(type)")
        }
        return store
    }

    private let dispatch = ("task.desktop", "t1", ["instruction": JSON.string("x")], "main")
    private let done = ("task.completed", "t1", ["conclusion": JSON.string("好了")], "desktop")
    private let restart = ("task.progress", "t1", ["phase": JSON.string("restart"), "round": JSON.number(2)], "desktop")

    @Test("结束后重新开始、没等到结果:算没跑完,轮次是第二轮;有了第二轮的结果就不算")
    func perRound() async throws {
        let cut = try await store([dispatch, done, restart])
        let items = UnfinishedTasks.find(in: try cut.events(ofType: "task.*"))
        #expect(items.map(\.taskID) == ["t1"])
        #expect(items.first?.round == 2)
        let whole = try await store([dispatch, done, restart, done])
        #expect(UnfinishedTasks.find(in: try whole.events(ofType: "task.*")).isEmpty)
    }

    @Test("往上转交的上一轮结果落在新一轮之后:新一轮仍算没跑完")
    func forwardedIsNotAResult() async throws {
        let copy = ("task.completed", "t1", ["conclusion": JSON.string("好了"), "forwarded": JSON.bool(true)], "desktop")
        let store = try await store([dispatch, done, restart, copy])
        #expect(UnfinishedTasks.find(in: try store.events(ofType: "task.*")).map(\.taskID) == ["t1"])
    }

    @Test("补发的说明写得出是 Vela 退出时没做完;主 Agent 提示词要它先问用户、不自己叫醒")
    func restartWording() {
        guard case .object(let body) = TaskBoardStartup.restartFailure("t1", round: 2).body else {
            return #expect(Bool(false))
        }
        #expect(body["detail"] == .string("Vela 退出时没做完"))
        let prompt = MainAgentPrompt.text
        #expect(prompt.contains("Vela 退出时没做完") && prompt.contains("等他说继续再捎话"))
    }

    @Test("补发的失败事件:第一轮的编号与原来逐字相同,第二轮起带轮次")
    func restartFailureID() {
        #expect(TaskBoardStartup.restartFailure("t1", round: 1).id == "restart-failed:t1")
        #expect(TaskBoardStartup.restartFailure("t1", round: 2).id == "restart-failed:t1:r2")
    }
}
