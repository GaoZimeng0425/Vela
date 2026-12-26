import AppKit

// 滚动动画(ScrollGlide)的两样纯逻辑:每一拍摆到哪儿;一个滚轮事件算不算用户接手

/// 一段路的账:这一拍偏移该摆到哪儿,或者发现偏移被别人挪了
struct GlidePath {
    enum Step: Equatable {
        /// 摆到这个偏移
        case move(CGFloat)
        /// 用户往上挪了:停下,交还给他
        case userTookOver(from: CGFloat)
    }

    /// 往回差这么多以内是按像素对齐带出来的,不算用户
    static let tolerance: CGFloat = 1

    /// 走到哪一成了(曲线之后,0–1)
    private(set) var progress: CGFloat = 0
    /// 上一拍摆完时:偏移、内容高、可视范围高
    private var last: (offset: CGFloat, content: CGFloat, viewport: CGFloat)?

    /// `offset` 是此刻的偏移,`target` 是此刻的最末。两种往回不算用户:内容高或可视范围同时变了的那一拍(系统在改估值),
    /// `carried` 时(上一拨手势的惯性余拍带的,见 WheelInput)
    mutating func step(offset: CGFloat, target: CGFloat, content: CGFloat, viewport: CGFloat, progress next: CGFloat,
                       carried: Bool = false) -> Step {
        if !carried, let last, offset < last.offset - Self.tolerance, content == last.content, viewport == last.viewport {
            return .userTookOver(from: last.offset)
        }
        // 离得太远:先直接到离终点一屏内,只走最后这一段
        let base = min(max(offset, target - viewport), target + viewport)
        let share = progress < 1 ? (next - progress) / (1 - progress) : 1
        progress = next
        return .move(next >= 1 ? target : base + (target - base) * share)
    }

    /// 实际摆到了哪儿(滚动视图会按像素取整)
    mutating func moved(to offset: CGFloat, content: CGFloat, viewport: CGFloat) {
        last = (offset, content, viewport)
    }
}

/// 动画走着时来了一个滚轮事件,只看这几样
struct WheelInput: Equatable {
    enum Verdict: Equatable {
        /// 用户新拨了一下:停下交给他
        case takeOver
        /// 上一拨手势的惯性余拍:吞掉,动画接着走
        case swallow
        /// 与列表无关
        case ignore
    }

    /// 触控板手势走到哪一步;普通滚轮两个都是空的
    var phase: NSEvent.Phase = []
    /// 惯性走到哪一步;空 = 不是惯性
    var momentum: NSEvent.Phase = []
    var deltaX: CGFloat = 0
    var deltaY: CGFloat
    /// 落点会滚到的是消息列表(输入框、审批卡的命令块、弹窗上的不是)
    var onList = true
    /// 两个方向的拨动都算接手(走向某一句时;走向最末时往最末拨是同一个方向,不算)
    var bothWays = false

    var verdict: Verdict {
        guard onList, abs(deltaY) > abs(deltaX) else { return .ignore }
        if !momentum.isEmpty { return .swallow }
        if deltaY < 0, !bothWays { return .ignore } // 往最末拨:和动画同一个方向,不用停
        if phase.isEmpty || phase.contains(.began) || phase.contains(.changed) { return .takeOver }
        return .ignore
    }
}

extension WheelInput {
    /// 这个点(窗口坐标)上的竖向滚动是不是归 `list`:从点到的视图往外找,第一个竖着滚得动的滚动视图是它才算
    /// (只能横滑的代码块滚不动竖向,事件会传给列表)
    @MainActor static func reaches(_ list: NSScrollView, at point: NSPoint) -> Bool {
        var view = list.window?.contentView?.superview?.hitTest(point)
        // 指示条的竖带:它把滚轮原样转给列表
        if let rail = view as? RailWheelView { return rail.target() === list }
        while let current = view {
            if let scroll = current as? NSScrollView {
                if scroll === list { return true }
                if (scroll.documentView?.frame.height ?? 0) > scroll.contentView.bounds.height + 1 { return false }
            }
            view = current.superview
        }
        return false
    }
}
