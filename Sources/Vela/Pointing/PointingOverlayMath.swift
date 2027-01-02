import AppKit
import Session

extension PointingOverlay {
    // MARK: - 纯函数(测试直接打这些)

    /// AppKit 全局坐标(底左原点)→ 屏幕点(左上原点,与 AX / CGEvent 同系):
    /// `screen.y = 主显示器整块高度 − appkit.y`,`x` 不变。主显示器整块高度取
    /// `frame.origin == .zero` 那块的 `frame.height`(不是 `visibleFrame`)。
    /// 副屏在主屏上方时 AppKit y 是负的,换出来的屏幕点 y 大于主屏高度——这是对的
    static func screenPoint(fromAppKit point: CGPoint, primaryHeight: CGFloat) -> CGPoint {
        CGPoint(x: point.x, y: primaryHeight - point.y)
    }

    /// 全局鼠标监视事件的位置 → 屏幕点(ADR-0057 评审必须修)。`NSEvent.location`(全局监视)
    /// 是「global display coordinates」= AppKit 全局坐标(底左原点、跨屏连续),与覆盖窗的
    /// `mouseMoved` 路终点(`window.convertPoint(toScreen:)` 的产物)同一坐标系,
    /// 换算同一个泉源 `screenPoint(fromAppKit:)`。纯函数,单测直接打
    static func screenPoint(fromGlobalMouseLocation location: CGPoint, primaryHeight: CGFloat) -> CGPoint {
        screenPoint(fromAppKit: location, primaryHeight: primaryHeight)
    }

    /// 反向换算:屏幕点 → AppKit 全局坐标(画记号时把屏幕点换回来)
    static func appKitPoint(fromScreen point: CGPoint, primaryHeight: CGFloat) -> CGPoint {
        CGPoint(x: point.x, y: primaryHeight - point.y)
    }

    /// 手势判定:按**按下那一刻**装填的工具交出手势。图钉钉在按下处(按住拖走也算);
    /// 选择器拖出去超过框选门槛是矩形(松手结算,ADR-0057),不到门槛按「点 + 悬停链上选中的层级」
    /// (`hoverLevel` nil = 悬停没读到链,按没认出兜底);
    /// 圈选交整笔,只点了一下没拖就是只有一个点的圈(首尾自动闭合由消费方处理);
    /// 截图拖出去够远是矩形(往哪边拖都行),只点一下、或拖不到门槛(手抖)按单击——取点下窗口的整窗
    static func gesture(tool: PointingTool, pressedAt: CGPoint, stroke: [CGPoint], hoverLevel: Int? = nil) -> PointingGesture {
        switch tool {
        case .pin: .pin(pressedAt)
        case .selector:
            if isDrag(from: pressedAt, stroke: stroke, threshold: selectorDragThreshold) {
                .selectBox(box: frame(from: pressedAt, to: stroke.last ?? pressedAt), pressedAt: pressedAt)
            } else {
                .select(point: pressedAt, level: hoverLevel)
            }
        case .lasso: .lasso(stroke.isEmpty ? [pressedAt] : stroke)
        case .arrow: .arrow(from: pressedAt, to: stroke.last ?? pressedAt)
        case .screenshot:
            if isDrag(from: pressedAt, stroke: stroke) {
                .screenshot(frame(from: pressedAt, to: stroke.last ?? pressedAt))
            } else {
                .screenshotWindow(pressedAt)
            }
        }
    }

    /// 拖出去多远才算「拖了一个框」:不到这个距离按单击处理——手抖不该变成一条细缝
    nonisolated static let dragThreshold: CGFloat = 12

    /// 选择器的框选门槛(ADR-0057 决定 2,8 点):比截图(12)紧——截图单击有「取点下窗口整窗」兜底,
    /// 门槛可以宽;选择器单击就是钉住,门槛要收得快
    static let selectorDragThreshold: CGFloat = 8

    /// 最后一笔离按下处够远才算拖(门槛由调用方给:截图 12、选择器 8)
    static func isDrag(from pressedAt: CGPoint, stroke: [CGPoint], threshold: CGFloat = dragThreshold) -> Bool {
        guard let last = stroke.last else { return false }
        return hypot(last.x - pressedAt.x, last.y - pressedAt.y) >= threshold
    }

    /// 两个对角点 → 正矩形(往哪边拖都行)
    static func frame(from a: CGPoint, to b: CGPoint) -> CGRect {
        CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))
    }

    /// 主显示器是哪块、整块多高:`NSScreen.screens` 里 `frame.origin == .zero` 的那块,找不到取 `.main`
    static func primaryHeight(of screens: [NSScreen]) -> CGFloat? {
        (screens.first { $0.frame.origin == .zero } ?? NSScreen.main)?.frame.height
    }
}
