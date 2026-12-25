import Session
import StatusSurface

/// 前台开始用、用完了怎么告诉用户(ADR-0025 第 9 节):浮窗说一句;真用过的再在对话里留一行
@MainActor
enum ForegroundNotice {
    static func report(_ event: ForegroundEvent, status: StatusArbiter, feed: ChatFeed) {
        switch event {
        case .began:
            status.inform("正在用你的键盘鼠标,用完告诉你")
        case .ended(_, _, used: false):
            status.inform("没有动你的键盘鼠标")
        case .ended(let by, let apps, used: true):
            let done = apps.isEmpty ? "前台用完了" : "前台用完了:\(apps.joined(separator: "、"))"
            let text = by == ForegroundEvent.mainAgent ? done : "\(by):\(done)"
            status.inform(text)
            feed.addNotice(text)
        }
    }
}
