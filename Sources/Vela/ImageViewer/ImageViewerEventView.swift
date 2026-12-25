import AppKit
import SwiftUI

struct ImageViewerEventSurface: NSViewRepresentable {
    let model: ImageViewerModel

    func makeNSView(context _: Context) -> ImageViewerEventView { ImageViewerEventView(model: model) }
    func updateNSView(_: ImageViewerEventView, context _: Context) {}
}

/// 盖满大图的事件面:点按 / 双击 / 拖动 / 双指滚动 / 捏合。底下的页面一概收不到。
/// 大图开着时它拿着第一响应者:打字、输入法组字、菜单里的粘贴都落不到看不见的输入框上
final class ImageViewerEventView: NSView {
    private struct Press {
        let start: CGPoint
        let last: CGPoint
        let moved: Bool
    }

    private let model: ImageViewerModel
    private var press: Press?
    /// 双击的第一下也落在这里才算:点缩略图打开大图时,手快的第二下不能变成放大
    private var sawFirstClick = false
    private var swipe = PageSwipe()

    init(model: ImageViewerModel) {
        self.model = model
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { nil }

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override var acceptsFirstResponder: Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.makeFirstResponder(self)
    }

    /// 单键在事件监视器里就归大图了;漏到这儿的不往下传,也不叫
    override func keyDown(with _: NSEvent) {}

    private func location(_ event: NSEvent) -> CGPoint {
        convert(event.locationInWindow, from: nil)
    }

    override func mouseDown(with event: NSEvent) {
        let point = location(event)
        // 连击里只有第一下算点按:第二下只管放大缩小;双击原图时第一下已经把大图打开,
        // 剩下的几下落到这里,不能当成点黑底又关掉
        press = Press(start: point, last: point, moved: event.clickCount > 1)
        if event.clickCount == 1 {
            sawFirstClick = true
        } else if event.clickCount == 2, sawFirstClick {
            sawFirstClick = false
            model.toggleZoom(at: point)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let press else { return }
        let point = location(event)
        if press.moved || hypot(point.x - press.start.x, point.y - press.start.y) >= ImageViewerStyle.clickSlop {
            self.press = Press(start: press.start, last: point, moved: true)
            model.pan(by: CGSize(width: point.x - press.last.x, height: point.y - press.last.y))
        }
    }

    override func mouseUp(with event: NSEvent) {
        if let press, !press.moved { model.click(at: location(event)) }
        press = nil
    }

    override func scrollWheel(with event: NSEvent) {
        if event.phase.contains(.began) { swipe = PageSwipe() }
        let step = event.hasPreciseScrollingDeltas ? 1 : ImageViewerStyle.wheelStep
        let delta = CGSize(width: event.scrollingDeltaX * step, height: event.scrollingDeltaY * step)
        if model.zoom.isZoomed {
            model.pan(by: delta)
        } else if !event.phase.isEmpty || !event.momentumPhase.isEmpty {
            let pages = swipe.move(by: delta)
            if pages != 0 { model.step(by: pages) }
        }
    }

    override func magnify(with event: NSEvent) {
        model.magnify(by: event.magnification, at: location(event))
    }

    // MARK: 光标

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.activeInKeyWindow, .inVisibleRect, .mouseMoved, .cursorUpdate],
                                       owner: self))
    }

    override func cursorUpdate(with _: NSEvent) { updateCursor() }
    override func mouseMoved(with _: NSEvent) { updateCursor() }

    private func updateCursor() {
        (model.zoom.isZoomed ? NSCursor.openHand : .arrow).set()
    }
}
