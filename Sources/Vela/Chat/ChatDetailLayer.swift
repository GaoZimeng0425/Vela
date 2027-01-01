import AppKit
import Combine
import StatusSurface
import SwiftUI

/// 点一粒字弹出的明细浮在哪(本轮用量、套餐额度、今日用量共用):盖在对话窗口内容之上,浮在那一粒下面、左缘对齐;
/// 右边放不下往左收,下面放不下(快到输入卡片了)翻到上面。开着才挂这一层。
/// 点别处、Esc、窗口不再是 key 时收起;那一粒不在了(换了一场对话、行没了)也收起
struct ChatDetailLayer<Card: View>: View {
    let anchor: Anchor<CGRect>
    /// 输入卡片在窗口里的位置:明细不压到它上面,点它也不算点别处
    var inputCard: Anchor<CGRect>?
    /// 那一粒所在的一行不接「点别处」:点旁边那一粒直接换过去(顶栏用)
    var sparesRow = false
    let close: @MainActor () -> Void
    /// 参数是那一粒下面还有多大地方
    @ViewBuilder let card: (CGSize) -> Card

    @State private var keys = SelectorMenuKeys()

    var body: some View {
        GeometryReader { proxy in
            let pill = proxy[anchor]
            let bottom = inputCard.map { proxy[$0].minY } ?? proxy.size.height
            let top = sparesRow ? min(pill.maxY, bottom) : 0
            let below = pill.maxY + ComposerPopup.gap
            let margin = ChatStyle.composerMargin
            let farthest = proxy.size.width - margin
            let above = pill.minY - ComposerPopup.gap
            ZStack(alignment: .topLeading) {
                Color.clear.allowsHitTesting(false) // 铺满:明细的位置从窗口左上角量起
                // 接「点别处」的那一层只铺到输入卡片的上沿:点输入框照常挪光标、打字,不被这一下吃掉
                Color.clear.frame(height: max(0, bottom - top)).contentShape(Rectangle()).onTapGesture(perform: close).padding(.top, top)
                // 明细多大排版时才知道,用对齐线摆:一遍就到位,不用先画出来再挪
                card(CGSize(width: max(0, proxy.size.width - margin * 2), height: max(0, bottom - below - margin)))
                    .alignmentGuide(.leading) { size in -max(margin, min(pill.minX, farthest - size.width)) }
                    .alignmentGuide(.top) { size in
                        -(below + size.height <= bottom ? below : max(0, above - size.height))
                    }
            }
        }
        .onAppear {
            // 只接管 Esc(收起明细);别的键回 false 照常放行,输入框里的回车、上下键不受影响
            keys.install { action in
                guard action == .close else { return false }
                close()
                return true
            }
        }
        .onDisappear {
            keys.remove()
            close()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in close() }
    }
}
