import AgentCore
import Foundation
import StatusSurface
import Testing
@testable import Session

/// 小事不打扰:报来的事回「不用说」的记号时不出回复;用户自己说的话照常回
@MainActor
@Suite("不用说的记号", .timeLimit(.minutes(5)))
struct SilentReplyTests {
    @Test("插件报来的事回记号:列表只有那件事,这一轮算安静;打字问的回同样的字照常显示", arguments: [
        (MainAgentInput.event(id: "event:1", source: .plugin, title: "通知中心", body: "一条小事", speaks: false), true),
        (.person(id: "event:1", source: .text, transcript: "你好"), false),
    ])
    func skipsOnlyReportedThings(input: MainAgentInput, quiet: Bool) async throws {
        let feed = ChatFeed()
        let main = MainAgentRunner(model: ControlledModel([ControlledModel.say(SilentReply.marker)]), tools: LedgerQuickTools(),
                                   status: StubStatus(), sessions: AgentSessions(), modelName: "m", feed: feed)
        var ends: [MainTurnEnd] = []
        main.onTurnEnded { ends.append($0) }
        main.receive(input)
        await main.settle()
        #expect(try #require(ends.first).quiet == quiet)
        #expect(feed.messages.contains { $0.kind == .assistant(SilentReply.marker) } == !quiet)
        #expect(feed.messages.count == (quiet ? 1 : 2))
    }

    private final class StubStatus: StatusPresenting {
        var gateChoices: GateChoices?
        func show(_ phase: SessionPhase) {}
        func showHeard(_ text: String?) {}
    }
}
