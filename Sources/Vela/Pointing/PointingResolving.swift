import CoreGraphics
import Foundation
import ScreenContext
import Session

/// 手势 → 元素与图(ADR-0019 第 1、4 条):选择器按「点 + 层级」钉(ADR-0050),拖框一次钉多处(ADR-0057),
/// 没认出按坐标兜底;旧图钉查那一点,落点就是它;圈选只取图(ADR-0049 第三轮真机反馈,元素交给选择器),截图取图不查元素。
/// 从 `PointingController.swift` 挪出来(控制器只管批、序号与落定,这里只管一条手势怎么变成元素与图)
enum PointingResolving {
    static func resolve(_ gesture: PointingGesture, generation: UInt64, with snapshotter: AXSnapshotter) -> ResolvedPointing {
        switch gesture {
        case .pin(let point):
            return ResolvedPointing(target: snapshotter.resolvePoint(point, generation: generation), point: point)
        case .select(let point, let level):
            guard let level else { return ResolvedPointing(target: nil, point: point) } // 悬停没读到链:按没认出兜底
            let target = snapshotter.pinChainLevel(at: point, level: level, generation: generation)
            return ResolvedPointing(target: target, point: point)
        case .selectBox(let box, let pressedAt):
            // 框选多选(ADR-0057 决定 2):树遍历收框内元素逐个钉,按阅读顺序连号;取链点用按下点(见 `pinElements`)
            let found = snapshotter.pinElements(in: box, pressedAt: pressedAt, generation: generation)
            guard !found.isEmpty else {
                // 一个都没收到:一条没认出的输入,落点框中心(渲染沿用「没认出元素」行)
                return ResolvedPointing(targets: [ResolvedTarget(element: nil,
                                                                 anchor: CGPoint(x: box.midX, y: box.midY))])
            }
            return ResolvedPointing(targets: found.map { ResolvedTarget(element: $0.element, anchor: $0.anchor) })
        case .arrow(let from, let to):
            // 两端各认一个元素;没拖开(手抖点了一下)只认那一点
            let start = ResolvedTarget(element: snapshotter.resolvePoint(from, generation: generation), anchor: from)
            guard hypot(to.x - from.x, to.y - from.y) >= PointingOverlay.dragThreshold else {
                return ResolvedPointing(targets: [start])
            }
            let end = PointingDestination(point: to, target: snapshotter.resolvePoint(to, generation: generation))
            return ResolvedPointing(targets: [start], destination: end)
        case .lasso, .screenshot, .screenshotWindow:
            return ResolvedPointing(target: nil, point: gesture.anchor) // 圈选走 `resolveLassoCrop`、截图走 `resolveScreenshot`;这里到不了
        }
    }

    /// 圈选 → 取图(ADR-0049 第三轮真机反馈):环外接矩形(太小的撑到 64×64 点)走截图同一条取图路,
    /// 环的重心是落点;不查元素。截不出图如实返回(只有范围与坐标),不报错
    static func resolveLassoCrop(
        _ loop: [CGPoint],
        capture: @Sendable (_ rect: CGRect) async -> Data?
    ) async -> ResolvedPointing {
        let point = LassoSampling.centroid(of: loop) ?? .zero
        guard let rect = LassoSampling.cropRect(of: loop) else {
            return ResolvedPointing(target: nil, point: point) // 空笔画:只有重心
        }
        guard let jpeg = await capture(rect) else {
            return ResolvedPointing(target: nil, point: point, region: rect) // 范围定下了、图没截出来
        }
        return ResolvedPointing(target: nil, point: point, region: rect, imageJPEG: jpeg)
    }

    /// 截图手势 → 取图(ADR-0019 决策 4,= 用户主动的 look):拖矩形取那一块;单击取点下窗口的整窗,
    /// 点不到窗口取整屏。范围定不下来或截不出来都如实返回(消息里写「截图没截到」),不钉元素、不查 ref
    static func resolveScreenshot(
        _ gesture: PointingGesture,
        windowBounds: @Sendable (_ point: CGPoint) -> CGRect?,
        displayFrame: @Sendable (_ point: CGPoint) -> CGRect?,
        capture: @Sendable (_ rect: CGRect) async -> Data?
    ) async -> ResolvedPointing {
        let point: CGPoint
        let rect: CGRect?
        switch gesture {
        case .screenshot(let dragged):
            point = CGPoint(x: dragged.maxX, y: dragged.maxY)
            rect = dragged
        case .screenshotWindow(let tapped):
            point = tapped
            rect = windowBounds(tapped) ?? displayFrame(tapped)
        case .pin, .select, .selectBox, .lasso, .arrow:
            return ResolvedPointing(target: nil, point: gesture.anchor) // 只有截图手势会到这里
        }
        guard let rect else { return ResolvedPointing(target: nil, point: point) }
        guard let jpeg = await capture(rect) else {
            return ResolvedPointing(target: nil, point: point, region: rect) // 范围定下了、图没截出来
        }
        return ResolvedPointing(target: nil, point: point, region: rect, imageJPEG: jpeg)
    }
}
