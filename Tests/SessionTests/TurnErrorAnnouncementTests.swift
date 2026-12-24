import AgentCore
import Foundation
import StatusSurface
import Testing
@testable import Session

/// 一轮出错时读屏念什么:对话窗口里打字的那一轮浮窗不出现,单独让读屏念;语音那一轮由浮窗念。两样各走各的,不会念两遍
@MainActor
@Suite("一轮出错的读屏播报", .timeLimit(.minutes(1)))
struct TurnErrorAnnouncementTests {
    private struct Broken: LocalizedError {
        var errorDescription: String? { "连不上模型" }
    }

    /// 浮窗收到的两样:上浮窗的出错、只念不上浮窗的出错
    private final class Panel: StatusPresenting {
        var onGateDecision: (@MainActor (Bool) -> Void)?
        var shownErrors: [String] = []
        var announcedErrors: [String] = []
        func show(_ phase: SessionPhase) { if case .error(let text) = phase { shownErrors.append(text) } }
        func announceError(_ message: String) { announcedErrors.append(message) }
    }

    /// 模型一问就出错,开一轮、等它收尾;经仲裁走一遍,与正式的接法一样
    private func failedTurn(_ input: MainAgentInput) async -> Panel {
        let panel = Panel()
        let arbiter = StatusArbiter(panel: panel)
        let main = MainAgentRunner(model: LedgerScriptedModel(results: [.failure(Broken())]), tools: LedgerQuickTools(),
                                   status: arbiter.presenter(for: .mainAgent), sessions: AgentSessions(), modelName: "m", feed: ChatFeed(),
                                   retryPolicy: RetryPolicy(maxRetries: 0))
        main.receive(input)
        await main.settle()
        return panel
    }

    @Test("打字的那一轮:只念一次,浮窗不出现")
    func typedTurn() async {
        let panel = await failedTurn(.person(id: "event:1", source: .text, transcript: "你好"))
        #expect(panel.announcedErrors == ["大脑出错:连不上模型"])
        #expect(panel.shownErrors.isEmpty)
    }

    @Test("语音的那一轮:照旧上一次浮窗、由浮窗念,不另外再念")
    func spokenTurn() async {
        let panel = await failedTurn(.person(id: "event:1", source: .voice, transcript: "你好"))
        #expect(panel.shownErrors == ["大脑出错:连不上模型"])
        #expect(panel.announcedErrors.isEmpty)
    }

    @Test("手机发来的、后台事件开的那一轮:人不在这台 Mac 的对话窗口前,不念", arguments: [
        MainAgentInput.person(id: "event:1", source: .phone, transcript: "你好"),
        MainAgentInput.event(id: "event:2", source: .task, title: "任务 t-1 完成", body: "结论:好了", speaks: false),
    ])
    func otherTurns(input: MainAgentInput) async {
        let panel = await failedTurn(input)
        #expect(panel.announcedErrors.isEmpty && panel.shownErrors.isEmpty)
    }
}
