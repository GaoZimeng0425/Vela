import Observation
import StatusSurface
import SwiftUI

/// 「回到最新」出不出。单放一个可观察对象:跨过门槛时只有那一粒自己重画,消息列表不跟着重算
@MainActor
@Observable
final class LatestOffer {
    private(set) var isShown = false

    /// 没变就不写:滚动每一拍都会进来
    func update(_ shown: Bool) {
        if isShown != shown { isShown = shown }
    }
}

/// 「回到最新」(docs/design/chat-window.md「消息列表」):浮在输入卡片顶边上方正中的一粒胶囊,
/// 审批卡盖着时在审批卡上方。盖在消息列表上、不占它的高;弹窗、拖放提示这些盖在它上面
struct LatestButtonLayer: View {
    let offer: LatestOffer
    /// 输入卡片在窗口里的位置
    let card: Anchor<CGRect>?
    /// 审批卡比输入卡片高出多少(没有审批是 0)
    let coverOverhang: CGFloat
    /// 列表可视范围的高:审批卡长到放不下这一粒时不出,免得压到顶栏上
    let listHeight: CGFloat
    let action: () -> Void
    /// 收走时它正拿着键盘焦点:焦点交给谁
    let returnFocus: () -> Void

    var body: some View {
        if let card, coverOverhang + DesignTokens.Spacing.sm + ChatStyle.controlHeight <= listHeight {
            GeometryReader { proxy in
                let frame = proxy[card]
                ZStack {
                    if offer.isShown {
                        LatestButton(action: action, returnFocus: returnFocus).transition(.opacity)
                    }
                }
                .frame(width: frame.width, height: ChatStyle.controlHeight)
                .microInteractionAnimation(value: offer.isShown)
                .position(x: frame.midX,
                          y: frame.minY - coverOverhang - DesignTokens.Spacing.sm - ChatStyle.controlHeight / 2)
            }
        }
    }
}

private struct LatestButton: View {
    let action: () -> Void
    let returnFocus: () -> Void
    /// 只有用键盘(全键盘操作)挪过来时才有;用鼠标点不拿焦点,输入框的光标原样
    @FocusState private var isFocused: Bool

    var body: some View {
        Button {
            let held = isFocused // 收走之后这个值可能已经被清掉,先记下
            action()
            if held { returnFocus() }
        } label: {
            HStack(spacing: DesignTokens.Spacing.xs) {
                Image(systemName: "arrow.down").font(DesignTokens.Typography.iconSm)
                    .accessibilityHidden(true)
                Text("回到最新").font(DesignTokens.Typography.label)
            }
            .foregroundStyle(SurfaceColors.text)
            .padding(.horizontal, DesignTokens.Spacing.md)
            .frame(height: ChatStyle.controlHeight)
            .contentShape(Capsule())
        }
        .buttonStyle(CapsuleButtonStyle())
        .focused($isFocused)
        .modifier(RaisedGlassCapsule())
        .onDisappear { if isFocused { returnFocus() } } // 不是点它收走的:自己翻回了底、审批卡把地方占了
    }
}
