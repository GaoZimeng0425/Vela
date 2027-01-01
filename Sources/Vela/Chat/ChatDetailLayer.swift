import AppKit
import Combine
import StatusSurface
import SwiftUI

/// 点一粒字弹出的明细浮在哪(本轮用量、套餐额度共用):盖在对话窗口内容之上,浮在那一粒下面、左缘对齐;
/// 右边放不下往左收,下面放不下(快到输入卡片了)翻到上面。开着才挂这一层。
/// 点别处、Esc、窗口不再是 key 时收起;那一粒不在了(换了一场对话、行没了)也收起
struct ChatDetailLayer<Card: View>: View {
    let anchor: Anchor<CGRect>
    /// 输入卡片在窗口里的位置:明细不压到它上面,点它也不算点别处
    var inputCard: Anchor<CGRect>?
    let close: @MainActor () -> Void
    @ViewBuilder let card: () -> Card

    @State private var keys = SelectorMenuKeys()

    var body: some View {
        GeometryReader { proxy in
            let pill = proxy[anchor]
            let bottom = inputCard.map { proxy[$0].minY } ?? proxy.size.height
            ZStack(alignment: .topLeading) {
                Color.clear.allowsHitTesting(false) // 铺满:明细的位置从窗口左上角量起
                // 接「点别处」的那一层只铺到输入卡片的上沿:点输入框照常挪光标、打字,不被这一下吃掉
                Color.clear.frame(height: max(0, bottom)).contentShape(Rectangle()).onTapGesture(perform: close)
                // 明细多大排版时才知道,用对齐线摆:一遍就到位,不用先画出来再挪
                card()
                    .alignmentGuide(.leading) { size in
                        -max(ChatStyle.composerMargin, min(pill.minX, proxy.size.width - ChatStyle.composerMargin - size.width))
                    }
                    .alignmentGuide(.top) { size in
                        let below = pill.maxY + ComposerPopup.gap
                        return -(below + size.height <= bottom ? below : max(0, pill.minY - ComposerPopup.gap - size.height))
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
