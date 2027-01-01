import StatusSurface
import SwiftUI

/// 顶栏上点得开明细的两粒(docs/design/chat-window.md「顶栏」)。一次只开一张,点另一粒直接换过去
enum HeaderDetail {
    case quota, usage

    /// 点了 `item` 那一粒之后开着哪一张
    static func toggled(_ open: HeaderDetail?, _ item: HeaderDetail) -> HeaderDetail? { open == item ? nil : item }
}

/// 把顶栏的明细挂到对话窗口内容上:开着才有这一层
struct HeaderDetailHookup: ViewModifier {
    @Binding var open: HeaderDetail?
    let quota: PlanQuotaMonitor?
    let usage: UsageTodayOffer?

    func body(content: Content) -> some View {
        content.overlayPreferenceValue(HeaderDetailAnchorKey.self) { anchor in
            if let open, let anchor {
                ChatDetailLayer(anchor: anchor, sparesRow: true, close: { self.open = nil }, card: { room in
                    switch open {
                    case .quota:
                        if let reading = quota?.reading {
                            // 「还有多久」每分钟走一格
                            TimelineView(.everyMinute) { _ in PlanQuotaDetailCard(text: PlanQuotaText(reading, now: Date())) }
                        }
                    case .usage:
                        if let usage { UsageTodayCard(rows: usage.rows, room: room) }
                    }
                })
            }
        }
    }
}

/// 点开着的那一粒在窗口里的位置
struct HeaderDetailAnchorKey: PreferenceKey {
    static var defaultValue: Anchor<CGRect>? { nil }

    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = nextValue() ?? value
    }
}
