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
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// 减少动态效果:不加过渡,直接到位。环境值之外也问 ReducedMotion(与滚动同一个开关,测试换得了)
    private var isStill: Bool { reduceMotion || ReducedMotion.isOn() }
    /// 过渡用到了哪个样子(测试看得见过渡接没接上)
    var observePose: @MainActor (LatestButtonPose) -> Void = { _ in }

    var body: some View {
        if let card, coverOverhang + DesignTokens.Spacing.sm + ChatStyle.controlHeight <= listHeight {
            GeometryReader { proxy in
                let frame = proxy[card]
                ZStack {
                    if offer.isShown {
                        LatestButton(action: action, returnFocus: returnFocus)
                            .transition(LatestButtonTransition(isStill: isStill, observe: observePose))
                    }
                }
                .frame(width: frame.width, height: ChatStyle.controlHeight)
                .animation(isStill ? nil : DesignTokens.Motion.stateChange, value: offer.isShown)
                .position(x: frame.midX,
                          y: frame.minY - coverOverhang - DesignTokens.Spacing.sm - ChatStyle.controlHeight / 2)
            }
        }
    }
}

/// 那一粒画成什么样:淡、缩放(锚在底边)、往输入卡片那一侧挪,三样叠在一起
struct LatestButtonPose: Equatable {
    let opacity: Double
    let scale: CGFloat
    /// 往下挪多少
    let drop: CGFloat

    static let shown = LatestButtonPose(opacity: 1, scale: 1, drop: 0)
    /// 出现之前、收走之后
    static let hidden = LatestButtonPose(opacity: 0, scale: 0.8, drop: DesignTokens.Spacing.md)
}

struct LatestButtonPoseEffect: ViewModifier {
    let pose: LatestButtonPose

    func body(content: Content) -> some View {
        content
            .opacity(pose.opacity)
            .scaleEffect(pose.scale, anchor: .bottom)
            .offset(y: pose.drop)
    }
}

/// 出现与收走:在两个样子之间走,同一条曲线(motion.state-change);走到一半反向从当下的位置折返(SwiftUI 的过渡自带)
private struct LatestButtonTransition: Transition {
    let isStill: Bool
    let observe: @MainActor (LatestButtonPose) -> Void

    func body(content: Content, phase: TransitionPhase) -> some View {
        let pose: LatestButtonPose = isStill || phase.isIdentity ? .shown : .hidden
        observe(pose)
        return content.modifier(LatestButtonPoseEffect(pose: pose))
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
