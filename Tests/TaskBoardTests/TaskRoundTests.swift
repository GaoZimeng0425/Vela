import Foundation
import Testing
@testable import TaskBoard

/// 结束的任务接着做:「重新开始」进度让卡从已结束回到已派,开下一轮
@Suite("任务的轮", .timeLimit(.minutes(5)))
struct TaskRoundTests {
    private func card(_ script: EventScript) throws -> (TaskCard, [TaskBoardRejection]) {
        let board = TaskLedger()
        let rejections = board.replay(script.events)
        return (try #require(board.card(taskID: "t1")), rejections)
    }

    private func finishedOnce() -> EventScript {
        var script = EventScript()
        script.dispatch("t1")
        script.progress("t1", "start")
        script.step("t1", "step", tool: "look", callID: "c1", note: "看了", ok: true)
        script.completed("t1", conclusion: "第一轮好了")
        return script
    }

    private func restart(_ script: inout EventScript, round: Int) {
        script.add("task.progress", "t1", from: "desktop", body: #"{"phase":"restart","round":\#(round)}"#)
    }

    @Test("第一轮不带轮次;捎话事件本身不让卡重新开工")
    func noticeAloneDoesNotRestart() throws {
        var script = finishedOnce()
        script.add("task.desktop.notice", "t1", from: "main", body: #"{"text":"再改改"}"#)
        let (card, rejections) = try card(script)
        #expect(rejections.isEmpty)
        #expect(card.round == 1)
        #expect(card.column == .completed)
        #expect(card.conclusion == "第一轮好了")
    }

    @Test("重新开始:卡回到已派,清掉上一轮的结局,步骤留着、本轮的另算;之后照常走到完成")
    func restartReopens() throws {
        var script = finishedOnce()
        restart(&script, round: 2)
        var (card, rejections) = try card(script)
        #expect(rejections.isEmpty)
        #expect(card.column == .dispatched)
        #expect(card.round == 2)
        #expect(card.conclusion == nil && card.endedAt == nil && card.startedAt == nil && card.worker == nil)
        #expect(card.noticesRead == nil && card.failureReason == nil)
        #expect(card.journalID == "j-t1")
        #expect(card.steps.count == 1 && card.roundSteps.isEmpty)
        script.progress("t1", "start")
        script.step("t1", "step", tool: "click", callID: "c1", note: "点了", ok: true)
        script.completed("t1", conclusion: "第二轮好了")
        (card, rejections) = try self.card(script)
        #expect(rejections.isEmpty)
        #expect(card.column == .completed && card.conclusion == "第二轮好了")
        #expect(card.steps.map(\.tool) == ["look", "click"])
        #expect(card.roundSteps.map(\.tool) == ["click"])
    }

    @Test("排队中就停掉的那一轮没有用量:卡上原来的留着")
    func usageSurvivesStoppedRound() throws {
        var script = EventScript()
        script.dispatch("t1")
        script.add("task.completed", "t1", from: "desktop", body: #"{"usage":{"input":10,"output":2,"total":12}}"#)
        restart(&script, round: 2)
        script.failed("t1", reason: "stopped")
        let (card, rejections) = try card(script)
        #expect(rejections.isEmpty)
        #expect(card.usage?.total == 12)
    }

    @Test("失败、已停止的也能重新开始;还没结束的套不上")
    func restartFromOtherColumns() throws {
        for reason in ["error", "stopped"] {
            var script = EventScript()
            script.dispatch("t1")
            script.progress("t1", "start")
            script.failed("t1", reason: reason)
            restart(&script, round: 2)
            let (card, rejections) = try card(script)
            #expect(rejections.isEmpty)
            #expect(card.column == .dispatched && card.failureReason == nil)
        }
        var script = EventScript()
        script.dispatch("t1")
        restart(&script, round: 2)
        let (card, rejections) = try card(script)
        #expect(rejections.count == 1)
        #expect(card.round == 1)
    }
}
