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

    /// `motion`:这扇窗口记着自己的开合的,替它记一笔
    static func animate(in motion: DisclosureMotion?, _ change: () -> Void) {
        motion?.movingUntil = end
        withAnimation(animation, change)
    }
}

/// 一扇窗口自己的开合正不正在走。任务小窗的高度要跟着内容一起变,才放一个(FloatingWindowFit);不放的窗口照样开合
@MainActor
final class DisclosureMotion {
    fileprivate var movingUntil: ContinuousClock.Instant?
    var isMoving: Bool { movingUntil.map { .now < $0 } ?? false }
}

extension EnvironmentValues {
    /// 这扇窗口记自己开合的地方;没放为 nil
    @Entry var disclosureMotion: DisclosureMotion?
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
    @Environment(\.disclosureMotion) private var motion

    var body: some View {
        Button { Disclosure.animate(in: motion, toggle) } label: { label }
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
            .padding(.bottom, 8) // 字到细线的空档也点得到:光一行字不到 20pt(DESIGN.md「控件的状态」)
            .contentShape(Rectangle())
        }
        .overlay(alignment: .bottom) { Rectangle().fill(SurfaceColors.edge).frame(height: 1) }
        .accessibilityLabel("\(label),\(open ? "收起" : "展开")这一轮的过程")
    }
}
