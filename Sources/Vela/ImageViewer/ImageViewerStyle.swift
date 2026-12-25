import SwiftUI

/// 看大图的尺寸与节奏里没有令牌可取的那些(DESIGN.md「看大图」与「Motion」;颜色、字号、圆角照旧取令牌)
enum ImageViewerStyle {
    /// 图注最多占这么宽、这么多行
    static let captionMaxWidth: CGFloat = 560
    static let captionLineLimit = 2
    /// 翻页时相邻两张之间的缝
    static let pageGap: CGFloat = 16
    /// 双指横扫多远算翻一页
    static let swipeDistance: CGFloat = 60
    /// 没有精确位移的滚轮,一格折成多少点
    static let wheelStep: CGFloat = 10
    /// 按下后挪动不到这么远仍算点按
    static let clickSlop: CGFloat = 4
    /// 关闭按钮的点击区
    static let buttonHit: CGFloat = 28

    /// 时长(秒):从原位放大 / 落回原位 / 直接淡出 / 翻页与双击缩放
    static let openSeconds: Double = 0.3
    static let closeSeconds: Double = 0.24
    static let fadeSeconds: Double = 0.2
    static let moveSeconds: Double = 0.28

    /// 放大、落回、翻页统一的缓动:cubic-bezier(.2, 0, 0, 1)
    static func motion(_ seconds: Double) -> Animation {
        .timingCurve(0.2, 0, 0, 1, duration: seconds)
    }
}
