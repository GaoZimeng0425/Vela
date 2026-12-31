import Foundation
import SessionCore
import StatusSurface
import Testing
@testable import Session

/// 打字的那一轮在跑、跑完都报得出来(对话窗口关着时出对话小卡);上次退出时没做完的那一轮也报
@MainActor
@Suite("对话窗口关着时看得到的那一轮", .timeLimit(.minutes(5)))
struct ChatClosedPanelTests {
    private final class Panel: StatusPresenting {
        var gateChoices: GateChoices?
        var shown: [SessionPhase] = []
        func show(_ phase: SessionPhase) { shown.append(phase) }
    }

    @Test("打字的那一轮:不上状态浮窗,从开轮到收尾都算在跑;收尾报出是这台 Mac 上起的哪件事")
    func typedTurnStaysOffThePanel() async throws {
        let model = ControlledModel([ControlledModel.say("整理好了")], holding: [1])
        let panel = Panel()
        let main = MainAgentRunner(model: model, tools: LedgerQuickTools(), status: panel, sessions: AgentSessions(), modelName: "m")
        var running: [Bool] = []
        main.onTypedTurnChanged = { [unowned main] in running.append(main.isTypedTurnRunning) }
        var ends: [MainTurnEnd] = []
        main.onTurnEnded { ends.append($0) }

        main.receive(.person(id: "event:1", source: .text, transcript: "整理下载"))
        await model.waitForRequests(1)
        #expect(running == [true])
        model.release(1)
        await main.settle()
        #expect(running == [true, false])
        #expect(panel.shown.isEmpty)
        let end = try #require(ends.first)
        #expect(end.startedHere && !end.announced && end.asked == "整理下载")
    }

    @Test("手机发来的、定时开的、说的:不出对话小卡;打字派出去的活回来了:出", arguments: [
        (MainAgentInput.person(id: "event:1", source: .phone, transcript: "你好"), false),
        (.person(id: "event:1", source: .voice, transcript: "你好"), false),
        (.event(id: "event:2", source: .schedule, title: "早报", body: "写早报", speaks: false, root: InputRoot(type: "schedule.morning", seq: 2)), false),
        (.event(id: "event:3", source: .task, title: "任务 t-1 完成", body: "结论:好了", speaks: false, root: InputRoot(type: "input.typed", seq: 1)), true),
    ])
    func onlyQuietTurnsStartedHere(input: MainAgentInput, shows: Bool) async {
        let main = MainAgentRunner(model: ControlledModel([ControlledModel.say("好")]), tools: LedgerQuickTools(), status: Panel(),
                                   sessions: AgentSessions(), modelName: "m")
        var changes = 0
        main.onTypedTurnChanged = { changes += 1 }
        main.receive(input)
        await main.settle()
        #expect(changes == (shows ? 2 : 0))
    }

    @Test("进程退出时没做完的那一轮:下次接回来报一次在办的事,再下次不重报")
    func cutShortTurnIsReportedOnce() async throws {
        let (first, root) = try tempSessions("cut-short")
        let session = try first.create(kind: AgentSessions.dialogueKind)
        _ = try session.append(.turnStart(TurnStartData(turn: 1)))
        let text = EventInputLabel.render(source: .text, title: "event:1", body: "用户说:「整理下载」")
        _ = try session.append(.userMessage(userMessage(id: "event:1", text: text)), surfaceOp: .append)
        await first.retire(session)

        for expected in [["整理下载"], []] {
            let sessions = try AgentSessions(root: root, warnings: { _ in })
            let main = makeMainRunner(ControlledModel([ControlledModel.say("好")]), sessions: sessions)
            var reported: [String] = []
            main.onTurnCutShort = { reported.append($0) }
            await main.recover()
            #expect(main.session?.id == session.id)
            #expect(reported == expected)
            await abandonProcess(main, sessions: sessions)
        }
    }
}
