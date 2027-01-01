import Foundation
import Session

/// 一轮的结局,说给没在看对话窗口的人:系统通知的标题与对话小卡上的标记用同一套
enum RunOutcome: Equatable {
    case done
    case stopped
    case unfinished

    init(_ ending: ChatFeed.Ending) {
        self = switch ending {
        case .done, .empty, .rewritten: .done
        case .interrupted: .stopped
        case .failed, .denied, .stepLimit, .stuck, .truncated: .unfinished
        }
    }

    var title: String {
        switch self {
        case .done: "回复好了"
        case .stopped: "停下了"
        case .unfinished: "没做完"
        }
    }
}

/// 对话窗口不在最前时,一轮收尾弹一条系统通知:回复好了、没做完、停下了。只管人在这台 Mac 上起的事
/// (手机、定时、Webhook、插件起的不弹;定时的推给手机,ADR-0061);语音那一轮已经念过结局的也不弹。
/// 系统没给通知权限时,改在状态浮窗上说一句
@MainActor
final class RunNotice {
    static let prefix = "run-"
    /// 浮窗上那一句最多多少字
    static let panelLimit = 80

    private let center: any ReminderCenter
    private let isChatInFront: @MainActor () -> Bool
    /// 没有通知权限时说在浮窗上:(那句话,是不是没做成)
    private let sayOnPanel: @MainActor (String, Bool) -> Void

    init(center: any ReminderCenter, isChatInFront: @escaping @MainActor () -> Bool,
         sayOnPanel: @escaping @MainActor (String, Bool) -> Void) {
        self.center = center
        self.isChatInFront = isChatInFront
        self.sayOnPanel = sayOnPanel
    }

    /// 主 Agent 一轮收尾了。交回在发的那件事(测试等它)
    @discardableResult
    func turnEnded(_ end: MainTurnEnd) -> Task<Void, Never>? {
        guard end.startedHere, !end.announced else { return nil }
        let outcome = RunOutcome(end.ending)
        let detail = outcome == .stopped ? "没做完就停了:按了 Esc、点了热键,或点了停止。"
            : SchedulePushCoordinator.excerpt(end.reason ?? end.reply)
        return post(outcome, about: end.asked, detail, failed: outcome == .unfinished)
    }

    /// 上次退出时有一轮没做完
    @discardableResult
    func cutShort(_ asked: String) -> Task<Void, Never>? {
        post(.stopped, about: asked, "Vela 退出或重启时还没做完,不会自己接着做。要继续就再说一次。", failed: true)
    }

    private func post(_ outcome: RunOutcome, about asked: String, _ body: String, failed: Bool) -> Task<Void, Never>? {
        guard !isChatInFront() else { return nil }
        let title = outcome.title
        let subtitle = asked.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let reminder = Reminder(identifier: Self.prefix + UUID().uuidString, title: title, subtitle: subtitle, body: body,
                                category: "", fireAt: nil)
        return Task { [center, sayOnPanel] in
            var access = await center.authorization()
            if access == .notDetermined { access = await center.requestAuthorization() }
            if access == .authorized {
                await center.post(reminder)
            } else {
                let line = "\(title):\(body)"
                sayOnPanel(line.count > Self.panelLimit ? line.prefix(Self.panelLimit - 1) + "…" : line, failed)
            }
        }
    }
}
