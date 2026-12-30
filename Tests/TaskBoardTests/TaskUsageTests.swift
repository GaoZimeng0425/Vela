import Foundation
import Testing
@testable import TaskBoard

/// 任务结果带用量合计(ADR-0026 第 3 节)与新的失败原因「输出被截断」(4.2)。这一批只收不显示
@Suite("任务卡上的用量", .timeLimit(.minutes(5)))
struct TaskUsageTests {
    @Test("结果事件正文里带了用量,卡上就有;没带为空;完成与失败两种结果都认")
    func usageOnCard() throws {
        var script = EventScript()
        script.dispatch("t1")
        script.add("task.completed", "t1", from: "desktop",
                   body: #"{"conclusion":"好了","usage":{"input":120,"output":30,"cachedInput":80,"total":150}}"#)
        script.dispatch("t2")
        script.add("task.failed", "t2", from: "desktop", body: #"{"reason":"error","usage":{"input":5,"output":1,"total":6}}"#)
        script.dispatch("t3")
        script.completed("t3")
        let board = TaskLedger()
        #expect(board.replay(script.events).isEmpty)
        #expect(try #require(board.card(taskID: "t1")).usage == TaskTokenUsage(input: 120, output: 30, cachedInput: 80, total: 150))
        #expect(try #require(board.card(taskID: "t2")).usage == TaskTokenUsage(input: 5, output: 1, total: 6))
        #expect(try #require(board.card(taskID: "t3")).usage == nil)
    }

    @Test("用量形状不对(缺项、不是对象、是小数、是空):当没报,结果事件照常收、卡照常走列")
    func malformedUsageIsIgnored() throws {
        var script = EventScript()
        let bodies = [#"{"conclusion":"一","usage":{"input":5}}"#, #"{"conclusion":"二","usage":"坏了"}"#,
                      #"{"conclusion":"三","usage":{"input":5.5,"output":1}}"#, #"{"conclusion":"四","usage":null}"#]
        for (index, body) in bodies.enumerated() {
            script.dispatch("t\(index)")
            script.add("task.completed", "t\(index)", from: "desktop", body: body)
        }
        script.dispatch("f")
        script.add("task.failed", "f", from: "desktop", body: #"{"reason":"error","usage":{"input":5}}"#)
        let board = TaskLedger()
        #expect(board.replay(script.events).isEmpty)
        for index in 0..<bodies.count {
            #expect(try #require(board.card(taskID: "t\(index)")).column == .completed)
            #expect(try #require(board.card(taskID: "t\(index)")).usage == nil)
        }
        #expect(try #require(board.card(taskID: "f")).column == .failed)
    }

    @Test("失败原因「输出被截断」:写法 truncated,往返不变")
    func truncatedReason() {
        #expect(TaskFailureReason(rawValue: "truncated") == .truncated)
        #expect(TaskFailureReason.truncated.rawValue == "truncated")
    }
}
