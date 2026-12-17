import AppKit
import SwiftUI

// MARK: - 动效与「减少动态效果」

/// 系统开了「减少动态效果」时,动效让位(DESIGN.md「动效」):状态切换与退场不加动画(时长归零),
/// 表示持续状态的符号动画停掉,只留静态的图标。系统设置只有一个,两边各读各的入口:
/// SwiftUI 的视图读环境里的 `accessibilityReduceMotion`(下面的 `stateChangeAnimation`),AppKit 那侧读这里
@MainActor
public enum ReducedMotion {
    /// 系统此刻是否开着。测试可以换成固定值
    public static var isOn: @MainActor () -> Bool = {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    /// 一个动效的时长:开着就归零
    public static func duration(_ seconds: TimeInterval) -> TimeInterval {
        isOn() ? 0 : seconds
    }
}

extension View {
    /// 状态切换的过渡(DESIGN.md 的 `motion.state-change`):系统开了「减少动态效果」就不加动画
    public func stateChangeAnimation<V: Equatable>(value: V) -> some View {
        modifier(StateChangeAnimation(value: value))
    }

    /// 悬停与按下这类小反馈的过渡(DESIGN.md 的 `motion.micro-interaction`):系统开了「减少动态效果」就不加动画
    public func microInteractionAnimation<V: Equatable>(value: V) -> some View {
        modifier(MicroInteractionAnimation(value: value))
    }
}

private struct StateChangeAnimation<V: Equatable>: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let value: V

    func body(content: Content) -> some View {
        content.animation(reduceMotion ? nil : DesignTokens.Motion.stateChange, value: value)
    }
}

private struct MicroInteractionAnimation<V: Equatable>: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let value: V

    func body(content: Content) -> some View {
        content.animation(reduceMotion ? nil : DesignTokens.Motion.microInteraction, value: value)
    }
}
