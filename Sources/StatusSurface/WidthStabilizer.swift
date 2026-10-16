import CoreGraphics

/// partial 更新防跳闪(工单 I6):字幕终稿往往比 partial 短,
/// 若面板随内容收缩会左右跳动——取历史最大文本宽度作为最小宽度,
/// 只在会话边界(新一轮听写开始/上一轮淡出收尾)重置。纯逻辑,单测覆盖。
struct WidthStabilizer: Equatable, Sendable {
    /// 历史最大文本宽度(0 = 未积累)
    private(set) var stableWidth: CGFloat = 0

    /// 记录一次实测宽度;只在变宽时抬升,永不收缩。
    mutating func note(_ measuredWidth: CGFloat) {
        guard measuredWidth > stableWidth else { return }
        stableWidth = measuredWidth
    }

    /// 会话边界:清零重新积累
    mutating func reset() {
        stableWidth = 0
    }
}
