import Foundation
import Session
import TaskBoard
import Testing
@testable import Vela

@MainActor
@Suite("任务卡上的轮次", .timeLimit(.minutes(1)))
struct TaskRoundUITests {
    private func entry(round: Int) -> ChatFeed.TaskEntry {
        ChatFeed.TaskEntry(taskID: "t-1", kind: "desktop", instruction: "建备忘录", stage: .running, round: round)
    }

    @Test("第一轮不标,第二轮起标「第 N 轮」")
    func label() {
        #expect(entry(round: 1).roundLabel == nil)
        #expect(entry(round: 2).roundLabel == "第 2 轮")
    }

    @Test("新一轮还没走第一步:当前这一步不写上一轮的最后一步")
    func currentStepOfThisRound() {
        let old = ChatFeed.TaskEntry.Step(tool: "look", note: "看了")
        var queued = ChatFeed.TaskEntry(taskID: "t-1", kind: "desktop", instruction: "x", stage: .dispatched, steps: [old],
                                        round: 2, roundStepStart: 1)
        #expect(queued.currentStep == nil)
        queued.steps.append(ChatFeed.TaskEntry.Step(tool: "click", note: "点了"))
        #expect(queued.currentStep?.tool == "click")
    }

    @Test("看板的轮次传到卡上")
    func bridged() throws {
        let board = TaskLedger()
        for (seq, type, body) in [(1, "task.desktop", #"{"instruction":"x"}"#), (2, "task.completed", "{}"),
                                  (3, "task.progress", #"{"phase":"restart","round":2}"#)] {
            try board.apply(TaskBoardEvent(seq: seq, type: type, subject: "t-1", source: "main", recordedAt: Double(seq),
                                           body: Data(body.utf8)))
        }
        #expect(TaskFeedBridge.entry(try #require(board.card(taskID: "t-1"))).round == 2)
    }

    @Test("关掉的小窗:接着做了新的一轮再弹出来")
    func dismissedReopens() {
        #expect(TaskPanelLayout.stillDismissed(["t-1": 1], tasks: ["t-1": entry(round: 1)]) == ["t-1"])
        #expect(TaskPanelLayout.stillDismissed(["t-1": 1], tasks: ["t-1": entry(round: 2)]).isEmpty)
    }
}
