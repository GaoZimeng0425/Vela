import Foundation
import Session

/// 对话窗口没开着时,一轮收尾弹一条系统通知:回复好了、没做完、停下了。只管人在这台 Mac 上起的事
/// (手机、定时、Webhook、插件起的不弹;定时的推给手机,ADR-0061);语音那一轮已经念过结局的也不弹。
/// 系统没给通知权限时,改在状态浮窗上说一句
@MainActor
final class RunNotice {
    static let prefix = "run-"
    /// 浮窗上那一句最多多少字
    static let panelLimit = 80

    private let center: any ReminderCenter
    private let isChatOpen: @MainActor () -> Bool
    /// 没有通知权限时说在浮窗上:(那句话,是不是没做成)
    private let sayOnPanel: @MainActor (String, Bool) -> Void

    init(center: any ReminderCenter, isChatOpen: @escaping @MainActor () -> Bool,
         sayOnPanel: @escaping @MainActor (String, Bool) -> Void) {
        self.center = center
        self.isChatOpen = isChatOpen
        self.sayOnPanel = sayOnPanel
    }

    /// 主 Agent 一轮收尾了。交回在发的那件事(测试等它)
    @discardableResult
    func turnEnded(_ end: MainTurnEnd) -> Task<Void, Never>? {
        guard end.startedHere, !end.announced else { return nil }
        let detail = SchedulePushCoordinator.excerpt(end.reason ?? end.reply)
        return switch end.ending {
        case .done, .empty, .rewritten: post("回复好了", about: end.asked, detail, failed: false)
        case .interrupted: post("停下了", about: end.asked, "没做完就停了:按了 Esc、点了热键,或点了停止。", failed: false)
        case .failed, .denied, .stepLimit, .stuck, .truncated: post("没做完", about: end.asked, detail, failed: true)
        }
    }

    /// 上次退出时有一轮没做完
    @discardableResult
    func cutShort(_ asked: String) -> Task<Void, Never>? {
        post("停下了", about: asked, "Vela 退出或重启时还没做完,不会自己接着做。要继续就再说一次。", failed: true)
    }

    private func post(_ title: String, about asked: String, _ body: String, failed: Bool) -> Task<Void, Never>? {
        guard !isChatOpen() else { return nil }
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
