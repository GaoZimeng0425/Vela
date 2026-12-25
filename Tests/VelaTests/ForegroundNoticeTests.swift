import AgentCore
import Session
import Testing
@testable import StatusSurface
@testable import Vela

/// 前台用完了告诉用户(ADR-0025 第 9 节):浮窗一句,用过的再在对话里留一行
@MainActor
@Suite("前台告知", .timeLimit(.minutes(1)))
struct ForegroundNoticeTests {
    final class Panel: StatusPresenting {
        var gateChoices: GateChoices?
        var shown: [SessionPhase] = []
        func show(_ phase: SessionPhase) { shown.append(phase) }
    }

    private func report(_ event: ForegroundEvent) -> (floating: [SessionPhase], chat: [String]) {
        let panel = Panel()
        let feed = ChatFeed()
        ForegroundNotice.report(event, status: StatusArbiter(panel: panel), feed: feed)
        return (panel.shown, feed.messages.compactMap { if case .notice(let text) = $0.kind { text } else { nil } })
    }

    @Test("开始用:只上浮窗")
    func began() {
        let said = report(.began(by: ForegroundEvent.mainAgent))
        #expect(said.floating == [.notice("正在用你的键盘鼠标,用完告诉你")])
        #expect(said.chat.isEmpty)
    }

    @Test("用完了:浮窗与对话里同一句;脚本没有应用名只说用完了")
    func ended() {
        let said = report(.ended(by: ForegroundEvent.mainAgent, apps: ["微信", "访达"], used: true))
        #expect(said.floating == [.notice("前台用完了:微信、访达")])
        #expect(said.chat == ["前台用完了:微信、访达"])
        #expect(report(.ended(by: ForegroundEvent.mainAgent, apps: [], used: true)).chat == ["前台用完了"])
    }

    @Test("干活 Agent 的前面写是哪件任务")
    func workerIsNamed() {
        let said = report(.ended(by: "任务 t-1(desktop:整理)", apps: ["访达"], used: true))
        #expect(said.chat == ["任务 t-1(desktop:整理):前台用完了:访达"])
        #expect(said.floating == [.notice("任务 t-1(desktop:整理):前台用完了:访达")])
    }

    @Test("没做成:只上浮窗,对话里不留行")
    func nothingDone() {
        let said = report(.ended(by: "任务 t-1(desktop:整理)", apps: ["访达"], used: false))
        #expect(said.floating == [.notice("没有动你的键盘鼠标")])
        #expect(said.chat.isEmpty)
    }
}
