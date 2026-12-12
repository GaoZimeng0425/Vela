import Foundation
import Testing
@testable import Session
@testable import TaskBoard
@testable import Vela

/// 看板 → 消息列表的转交(ADR-0024 4.7 第 1 条)
@MainActor
@Suite("TaskFeedBridge")
struct TaskFeedBridgeTests {
    private func event(_ seq: Int, _ type: String, _ subject: String, source: String, body: String = "{}") -> TaskBoardEvent {
        TaskBoardEvent(seq: seq, type: type, subject: subject, source: source, recordedAt: Double(seq), body: Data(body.utf8))
    }

    private func eventually(_ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return condition()
    }

    @Test("开始时搬现有的卡(重放出来的),之后的变化跟着走:列、谁在做、步骤、结论、会话记录 id")
    func followsBoard() async throws {
        let board = TaskLedger()
        try board.apply(event(1, "task.desktop", "t-1", source: "main", body: #"{"instruction":"建备忘录"}"#))
        let feed = ChatFeed()
        let bridge = TaskFeedBridge(feed: feed)
        bridge.start(board: board)
        #expect(feed.tasks["t-1"]?.stage == .dispatched)
        #expect(feed.tasks["t-1"]?.instruction == "建备忘录")

        try board.apply(event(2, "task.progress", "t-1", source: "desktop", body: #"{"phase":"start","journalID":"j-0"}"#))
        // 开工就带会话记录 id:运行中(以及崩溃后)就能点开步骤
        #expect(await eventually { feed.tasks["t-1"]?.journalID == "j-0" })
        try board.apply(event(3, "task.progress", "t-1", source: "desktop",
                              body: #"{"phase":"step","tool":"click","note":"点了","callID":"c1"}"#))
        #expect(await eventually { feed.tasks["t-1"]?.steps == [.init(tool: "click", note: "点了", callID: "c1")] })
        #expect(feed.tasks["t-1"]?.stage == .running)
        #expect(feed.tasks["t-1"]?.worker == "desktop")

        try board.apply(event(4, "task.completed", "t-1", source: "desktop",
                              body: #"{"conclusion":"建好了","journalID":"j-1","noticesRead":0,"noticesUnread":0}"#))
        #expect(await eventually { feed.tasks["t-1"]?.stage == .completed })
        #expect(feed.tasks["t-1"]?.conclusion == "建好了")
        #expect(feed.tasks["t-1"]?.journalID == "j-1")
        bridge.stop()
    }

    @Test("失败与停止的原因换成人话")
    func failureText() throws {
        let board = TaskLedger()
        try board.apply(event(1, "task.desktop", "t-1", source: "main", body: #"{"instruction":"x"}"#))
        try board.apply(event(2, "task.failed", "t-1", source: "app", body: #"{"reason":"processRestart"}"#))
        try board.apply(event(3, "task.desktop", "t-2", source: "main", body: #"{"instruction":"y"}"#))
        try board.apply(event(4, "task.failed", "t-2", source: "desktop", body: #"{"reason":"approvalDenied","detail":"执行命令?ls"}"#))
        #expect(TaskFeedBridge.entry(try #require(board.card(taskID: "t-1"))).failure == "进程重启,没做完")
        #expect(TaskFeedBridge.entry(try #require(board.card(taskID: "t-2"))).failure == "放行被拒:执行命令?ls")
        #expect(TaskFeedBridge.entry(try #require(board.card(taskID: "t-2"))).stage == .failed)
    }
}
