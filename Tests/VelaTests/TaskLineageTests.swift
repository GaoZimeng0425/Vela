import AgentCore
import Foundation
import Testing
@testable import Session
@testable import TaskBoard
@testable import Vela

/// 谁派了谁:看板从派活事件重放出来,家谱在 `TaskLineage` 里现推(ADR-0044)
@MainActor
@Suite("任务家谱", .timeLimit(.minutes(1)))
struct TaskLineageTests {
    private func event(_ seq: Int, _ type: String, _ subject: String, source: String = "desktop", body: String) -> TaskBoardEvent {
        TaskBoardEvent(seq: seq, type: type, subject: subject, source: source, recordedAt: Double(seq), body: Data(body.utf8))
    }

    private func dispatch(_ seq: Int, _ id: String, by parent: String? = nil) -> TaskBoardEvent {
        let by = parent.map { #","by":"\#($0)""# } ?? ""
        return event(seq, "task.desktop", id, body: #"{"instruction":"\#(id)"\#(by)}"#)
    }

    private func lineage(_ events: [TaskBoardEvent]) -> TaskLineage {
        let board = TaskLedger()
        #expect(board.replay(events).isEmpty)
        return TaskLineage(Dictionary(uniqueKeysWithValues: board.allCards.map { ($0.taskID, TaskFeedBridge.entry($0)) }))
    }

    private func done(_ seq: Int, _ id: String) -> TaskBoardEvent {
        event(seq, "task.completed", id, body: #"{"conclusion":"好","journalID":"j","noticesRead":0,"noticesUnread":0}"#)
    }

    private func wait(_ seq: Int, _ id: String) -> TaskBoardEvent {
        event(seq, "task.progress", id, body: #"{"phase":"step","tool":"dispatch_task","note":"在等 2 件","callID":"wait-ab","ok":true}"#)
    }

    private func start(_ seq: Int, _ id: String) -> TaskBoardEvent {
        event(seq, "task.progress", id, body: #"{"phase":"start","journalID":"j"}"#)
    }

    @Test("三层:上级、直接下级按派出先后、整棵没结束的、最上面那件")
    func threeLevels() {
        let tree = lineage([dispatch(1, "a"), dispatch(2, "b", by: "a"), dispatch(3, "c", by: "a"), dispatch(4, "d", by: "b"), done(5, "b")])
        #expect(tree.parent(of: "d")?.taskID == "b" && tree.parent(of: "a") == nil)
        #expect(tree.children(of: "a").map(\.taskID) == ["b", "c"])
        #expect(tree.descendants(of: "a").map(\.taskID) == ["b", "c", "d"])
        #expect(tree.unfinishedDescendants(of: "a").map(\.taskID) == ["c", "d"])
        #expect(tree.topmost(of: "d") == "a" && tree.topmost(of: "a") == "a")
    }

    @Test("旧事件没有 by:谁也不挂在谁下面")
    func oldEvents() {
        let tree = lineage([dispatch(1, "a"), dispatch(2, "b")])
        #expect(tree.parent(of: "b") == nil && tree.children(of: "a").isEmpty && tree.topmost(of: "b") == "b")
    }

    @Test("上级的卡不在:当没有上级")
    func missingParent() {
        let tree = lineage([dispatch(1, "b", by: "gone")])
        #expect(tree.parent(of: "b") == nil && tree.topmost(of: "b") == "b")
    }

    @Test("by 不是字符串:当没写,卡照样建得出来", arguments: ["5", "null", "{}", #"["a"]"#])
    func unreadableDispatcher(_ by: String) throws {
        let board = TaskLedger()
        let card = try board.apply(event(1, "task.desktop", "b", body: #"{"instruction":"x","by":\#(by)}"#))
        #expect(card.instruction == "x" && card.dispatchedBy == nil)
    }

    @Test("家谱没变不重算;任务变了算一次")
    func cache() {
        let cache = TaskLineageCache()
        let entry = ChatFeed.TaskEntry(taskID: "a", kind: "desktop", instruction: "x", stage: .running)
        var tasks = ["a": entry]
        for _ in 0..<3 { _ = cache.lineage(of: tasks) }
        #expect(cache.builds == 1)
        tasks["a"]?.stage = .completed
        #expect(cache.lineage(of: tasks).entry("a")?.stage == .completed && cache.builds == 2)
    }

    /// 对话窗口一次刷新里家谱这部分:500 件任务、50 张卡。上限放得很宽,只拦住量级上的退步;数字打在输出里
    @Test("500 件任务、50 张卡刷新一次的耗时", arguments: [1, 10, 500])
    func refreshCost(_ perTree: Int) {
        let steps = (0..<20).map { ChatFeed.TaskEntry.Step(tool: "run_script", note: "退出码 0", callID: "c\($0)", detail: "翻一翻下载目录里的报表") }
        let tasks = Dictionary(uniqueKeysWithValues: (0..<500).map { index in
            let root = index / perTree * perTree
            return ("t\(index)", ChatFeed.TaskEntry(taskID: "t\(index)", kind: "desktop", instruction: "整理第 \(index) 批报表。下周一要用",
                                                    stage: .running, steps: steps, dispatchedAt: Double(index),
                                                    dispatchedBy: index == root ? nil : "t\(root)"))
        })
        let shown = (0..<50).map { "t\($0 * 10)" }
        let cache = TaskLineageCache()
        let refresh = { for id in shown { _ = cache.kinship(id, in: tasks) } }
        let clock = ContinuousClock()
        let first = clock.measure(refresh)
        let again = clock.measure(refresh)
        print("家谱耗时 每棵 \(perTree) 件:任务变了的一次 \(first),任务没变的一次 \(again)")
        #expect(cache.builds == 1 && first < .seconds(1) && again < .seconds(1))
    }

    @Test("记号成环:走到转回来为止,不打转")
    func cycle() {
        let tree = lineage([dispatch(1, "a", by: "b"), dispatch(2, "b", by: "a"), dispatch(3, "s", by: "s")])
        #expect(tree.descendants(of: "a").map(\.taskID) == ["b"])
        #expect(["a", "b"].contains(tree.topmost(of: "a")))
        #expect(tree.parent(of: "s") == nil && tree.children(of: "s").isEmpty)
    }

    @Test("在等:最后一步是等待记录时列出没结束的直接下级;都回来了是空的;接着走一步就不算在等")
    func waiting() throws {
        let base = [dispatch(1, "a"), start(2, "a"), dispatch(3, "b", by: "a"), dispatch(4, "c", by: "a"), wait(5, "a")]
        #expect(lineage(base).awaited(by: "a")?.map(\.taskID) == ["b", "c"])
        #expect(lineage(base + [done(6, "b")]).awaited(by: "a")?.map(\.taskID) == ["c"])
        #expect(lineage(base + [done(6, "b"), done(7, "c")]).awaited(by: "a")?.isEmpty == true)
        let resumed = event(8, "task.progress", "a", body: #"{"phase":"step","tool":"click","note":"点了","callID":"c9"}"#)
        #expect(lineage(base + [resumed]).awaited(by: "a") == nil)
        #expect(lineage([dispatch(1, "a"), start(2, "a")]).awaited(by: "a") == nil)
    }

    @Test("第二轮与重启后重放:派它的仍认得;重启补了失败以后不再在等、没有没做完的")
    func restartAndSecondRound() {
        let again = event(5, "task.progress", "b", body: #"{"phase":"restart","round":2}"#)
        let round = lineage([dispatch(1, "a"), dispatch(2, "b", by: "a"), start(3, "b"), done(4, "b"), again])
        #expect(round.parent(of: "b")?.taskID == "a" && round.children(of: "a").map(\.round) == [2])
        let restart = { (seq: Int, id: String) in
            self.event(seq, "task.failed", id, source: "app", body: #"{"reason":"processRestart"}"#)
        }
        let after = lineage([dispatch(1, "a"), start(2, "a"), dispatch(3, "b", by: "a"), wait(4, "a"), restart(5, "a"), restart(6, "b")])
        #expect(after.children(of: "a").map(\.taskID) == ["b"])
        #expect(after.awaited(by: "a") == nil && after.unfinishedDescendants(of: "a").isEmpty)
    }

    @Test("等待记录:写「在等 N 件」、点不开、不进统计")
    func waitStep() throws {
        let board = TaskLedger()
        _ = board.replay([dispatch(1, "a"), start(2, "a"), wait(3, "a")])
        let card = try #require(board.card(taskID: "a"))
        let step = try #require(TaskFeedBridge.entry(card).steps.first)
        #expect(step.callID == nil && ActivityText(step: step).line == "在等 2 件")
        let click = ChatFeed.TaskEntry.Step(tool: "click", note: "点了")
        #expect(ActivityStats([ActivityText(step: click), ActivityText(step: step)], running: true)
            == ActivityStats([ActivityText(step: click)], running: true))
    }
}
