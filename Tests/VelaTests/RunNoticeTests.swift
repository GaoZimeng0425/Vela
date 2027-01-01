import Foundation
import Testing
@testable import Session
@testable import Vela

/// 对话窗口不在最前时,一轮收尾弹的系统通知:什么结局说什么、什么时候不弹、没有通知权限时去哪
@MainActor
@Suite("一轮收尾的通知", .timeLimit(.minutes(5)))
struct RunNoticeTests {
    private final class Spoken { var lines: [(text: String, failed: Bool)] = [] }

    private nonisolated static func end(_ ending: ChatFeed.Ending, reason: String? = nil, startedHere: Bool = true,
                                        announced: Bool = false) -> MainTurnEnd {
        MainTurnEnd(inputs: ["event:1"], roots: [], answeredPerson: true, ending: ending, reason: reason, reply: reason ?? "**都**归好了",
                    startedHere: startedHere, announced: announced, asked: "整理\n下载")
    }

    private func make(open: Bool = false, access: ReminderAuthorization = .authorized) -> (RunNotice, FakeReminderCenter, Spoken) {
        let center = FakeReminderCenter(), spoken = Spoken()
        center.status = access
        return (RunNotice(center: center, isChatInFront: { open }) { spoken.lines.append(($0, $1)) }, center, spoken)
    }

    @Test("做完、出错、被停下各弹一条,写明是哪件事与结果", arguments: [
        (end(.done), "回复好了", "都归好了"),
        (end(.failed, reason: "大脑出错:连不上模型"), "没做完", "大脑出错:连不上模型"),
        (end(.interrupted, reason: "打断"), "停下了", "没做完就停了:按了 Esc、点了热键,或点了停止。"),
    ])
    func posts(end: MainTurnEnd, title: String, body: String) async throws {
        let (notice, center, spoken) = make()
        await notice.turnEnded(end)?.value
        let posted = try #require(center.posted.first)
        #expect(center.posted.count == 1 && spoken.lines.isEmpty)
        #expect(posted.title == title && posted.subtitle == "整理 下载" && posted.body == body && posted.fireAt == nil)
    }

    @Test("窗口在最前、不是这台 Mac 上起的、已经念过结局的:不弹")
    func staysQuiet() {
        #expect(make(open: true).0.turnEnded(Self.end(.done)) == nil)
        #expect(make().0.turnEnded(Self.end(.done, startedHere: false)) == nil)
        #expect(make().0.turnEnded(Self.end(.done, announced: true)) == nil)
    }

    @Test("系统没给通知权限:改在浮窗上说一句,没做成的按出错说")
    func fallsBackToPanel() async {
        let (notice, center, spoken) = make(access: .denied)
        await notice.turnEnded(Self.end(.failed, reason: "大脑出错:连不上模型"))?.value
        #expect(center.posted.isEmpty)
        #expect(spoken.lines.map(\.text) == ["没做完:大脑出错:连不上模型"] && spoken.lines.map(\.failed) == [true])
    }
}
