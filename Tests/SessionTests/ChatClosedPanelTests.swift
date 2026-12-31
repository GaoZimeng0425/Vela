import Foundation
import SessionCore
import StatusSurface
import Testing
@testable import Session

/// 对话窗口没开着时,打字的那一轮也看得到在跑、跑完;上次退出时没做完的那一轮报得出来
@MainActor
@Suite("对话窗口关着时的状态浮窗", .timeLimit(.minutes(5)))
struct ChatClosedPanelTests {
    private final class Panel: StatusPresenting {
        var gateChoices: GateChoices?
        var shown: [SessionPhase] = []
        func show(_ phase: SessionPhase) { shown.append(phase) }
    }

    private static let thinking = SessionPhase.thinking(detail: "")

    @Test("跑到一半关窗:当场上浮窗;再开窗:当场收起;又关着跑完:浮窗收起,报出是这台 Mac 上起的哪件事")
    func followsTheWindow() async throws {
        let model = ControlledModel([ControlledModel.say("整理好了")], holding: [1])
        let panel = Panel()
        let main = MainAgentRunner(model: model, tools: LedgerQuickTools(), status: panel, sessions: AgentSessions(), modelName: "m")
        var open = true
        main.isChatOpen = { open }
        var ends: [MainTurnEnd] = []
        main.onTurnEnded { ends.append($0) }

        main.receive(.person(id: "event:1", source: .text, transcript: "整理下载"))
        await model.waitForRequests(1)
        #expect(panel.shown.isEmpty)
        open = false
        main.refreshPanel()
        #expect(panel.shown == [Self.thinking])
        open = true
        main.refreshPanel()
        #expect(panel.shown == [Self.thinking, .idle])
        open = false
        main.refreshPanel()
        model.release(1)
        await main.settle()
        #expect(panel.shown == [Self.thinking, .idle, Self.thinking, .idle])
        let end = try #require(ends.first)
        #expect(end.startedHere && !end.announced && end.asked == "整理下载")
    }

    @Test("手机发来的、定时开的:窗口关着也不上浮窗;打字派出去的活回来了:上", arguments: [
        (MainAgentInput.person(id: "event:1", source: .phone, transcript: "你好"), false),
        (.event(id: "event:2", source: .schedule, title: "早报", body: "写早报", speaks: false, root: InputRoot(type: "schedule.morning", seq: 2)), false),
        (.event(id: "event:3", source: .task, title: "任务 t-1 完成", body: "结论:好了", speaks: false, root: InputRoot(type: "input.typed", seq: 1)), true),
    ])
    func onlyWhatStartedHere(input: MainAgentInput, shows: Bool) async {
        let panel = Panel()
        let main = MainAgentRunner(model: ControlledModel([ControlledModel.say("好")]), tools: LedgerQuickTools(), status: panel,
                                   sessions: AgentSessions(), modelName: "m")
        main.isChatOpen = { false }
        main.receive(input)
        await main.settle()
        #expect(panel.shown.isEmpty != shows)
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
