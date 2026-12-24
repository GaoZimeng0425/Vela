import StatusSurface
import SwiftUI

/// 开合只有这一种做法(DESIGN.md「开合」):任务卡、工具组、点开一步、一轮的组头都用它。
/// 箭头是同一个符号原地转,占的格子固定;箭头、子行的淡入淡出、高度走同一条曲线
@MainActor
enum Disclosure {
    /// 箭头占的格子,边长与工具图标的格子相同,上下两行左缘对得齐
    static let slot: CGFloat = ActivityMetrics.iconSlot

    /// 走到一半再点,从当下的位置接着走;系统开了「减弱动态效果」就没有动画,直接到位
    static var animation: Animation? { ReducedMotion.isOn() ? nil : DesignTokens.Motion.stateChange }

    /// 此刻开始的开合走完的时刻;没有动画为 nil
    static var end: ContinuousClock.Instant? { ReducedMotion.isOn() ? nil : .now + .seconds(DesignTokens.Motion.stateChangeDuration) }

    /// 最近一次开合走完的时刻
    private static var movingUntil: ContinuousClock.Instant?
    /// 有开合正在走。任务小窗靠它决定高度是跟着内容一起变,还是照新来的步骤直接到位
    static var isMoving: Bool { movingUntil.map { .now < $0 } ?? false }

    static func animate(_ change: () -> Void) {
        movingUntil = end
        withAnimation(animation, change)
    }
}

/// 开合用的箭头:收着朝右,展开原地转 90 度
struct DisclosureChevron: View {
    let open: Bool

    var body: some View {
        Image(systemName: "chevron.right")
            .font(DesignTokens.Typography.iconXs)
            .rotationEffect(.degrees(open ? 90 : 0))
            .frame(width: Disclosure.slot, height: Disclosure.slot)
            .accessibilityHidden(true) // 展开没有,写在按钮的读屏文字里
    }
}

/// 点一下展开或收起的那一行。动画从这里起:列表里它下面的东西也跟着同一条曲线让位
struct DisclosureButton<Label: View>: View {
    let toggle: () -> Void
    @ViewBuilder let label: Label

    var body: some View {
        Button { Disclosure.animate(toggle) } label: { label }
            .buttonStyle(.plain)
    }
}

/// 轮的组头(照 ZCode):一行字加一个箭头,下面一道细线;点一下展开或收起这一轮的过程(见 Disclosure)
struct HistoryHeader: View {
    let label: String
    let open: Bool
    let toggle: () -> Void

    var body: some View {
        DisclosureButton(toggle: toggle) {
            HStack(spacing: 4) {
                Text(label)
                DisclosureChevron(open: open)
            }
            .font(DesignTokens.Typography.body)
            .modifier(HoverBrightenedText()) // 悬停时字提到主色(DESIGN.md「控件的状态」)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .padding(.bottom, 8)
        .overlay(alignment: .bottom) { Rectangle().fill(SurfaceColors.edge).frame(height: 1) }
        .accessibilityLabel("\(label),\(open ? "收起" : "展开")这一轮的过程")
    }
}
