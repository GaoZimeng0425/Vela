import AppKit

/// 记号右上角的一粒小圆钮(ADR-0049 第三轮真机反馈:「每个框选/线选/图钉右上角有个 x 可以关闭」):
/// 骑在记号胶囊的右上角上,是独立的小浮窗(不夺焦、不激活),常显;点了撤这一处
/// (账、记号与笔迹、对话窗口里的指向块一起没,经 `PointingOverlay.onMarkerRemove` 报出去)。
/// 三件工具都有,两路(按住说话、对话窗口)都有。
@MainActor
enum PointingMarkerClose {
    /// 小窗的边长(圆钮 18 点见方左右)
    static let side: CGFloat = 18

    /// x 小窗的框:居中骑在胶囊矩形的右上角上(`capsule` 与返回值同一坐标空间,y 向上)
    static func frame(onCapsule capsule: NSRect, side: CGFloat = PointingMarkerClose.side) -> NSRect {
        NSRect(x: capsule.maxX - side / 2, y: capsule.maxY - side / 2, width: side, height: side)
    }

    /// 真窗:建窗参数照覆盖窗(`PointingOverlay.makeWindow`),只有两处不同——不穿透(要接点击)、
    /// 层级虽同为浮窗级减一,但总在覆盖窗之上(覆盖窗置前后小窗再置前一次)、胶囊(浮窗级)之下。
    /// 不穿透只对真人:窗口号仍登记进 `ClickThroughWindows`(坐标点击的属主查询越过它,
    /// 模拟的坐标点击走定向投递,这粒小钮拦不着),登记在 `PointingOverlay.registerClickThrough`
    static func makeWindow(frame: NSRect, containing button: MarkerCloseButton) -> any OverlayWindowing {
        let panel = PointingOverlayPanel(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered, defer: false)
        panel.title = "Vela 指点" // 没有标题栏,名字只给读屏与窗口列表;读屏念的是按钮自己的标签
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue - 1)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.ignoresMouseEvents = false // 与覆盖窗唯一的实质差别:这粒钮要接得住真人的点击
        button.frame = NSRect(origin: .zero, size: frame.size)
        button.autoresizingMask = [.width, .height]
        panel.contentView = button
        return panel
    }
}

/// 小圆钮:底与描边用记号胶囊同一套墨色(黑 65%、白 20% 细边,`InkAlpha` 的具名常量),
/// 中间一个白色 x;悬停变亮;在钮内松开鼠标才报移除
@MainActor
final class MarkerCloseButton: NSView {
    /// 点了(在钮内松开鼠标):overlay 据此报 `onMarkerRemove`
    var onRemove: (() -> Void)?
    /// 读屏念的「移除第 N 处指向」(N 是序号,由 overlay 在摆小窗时给)
    var label = "移除指向"

    private var hovering = false
    private var pressed = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        let area = NSTrackingArea(rect: .zero, options: [.activeAlways, .inVisibleRect, .mouseEnteredAndExited], owner: self)
        addTrackingArea(area)
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        let area = NSTrackingArea(rect: .zero, options: [.activeAlways, .inVisibleRect, .mouseEnteredAndExited], owner: self)
        addTrackingArea(area)
    }

    override func draw(_ dirtyRect: NSRect) {
        let diameter = min(bounds.width, bounds.height)
        let circle = NSBezierPath(ovalIn: NSRect(
            x: (bounds.width - diameter) / 2, y: (bounds.height - diameter) / 2, width: diameter, height: diameter))
        let backdrop = (hovering || pressed) ? InkAlpha.markerBackdrop + 0.15 : InkAlpha.markerBackdrop
        NSColor.black.withAlphaComponent(min(backdrop, 1)).setFill()
        circle.fill()
        NSColor.white.withAlphaComponent((hovering || pressed) ? InkAlpha.markerBorder + 0.15 : InkAlpha.markerBorder).setStroke()
        circle.lineWidth = 1
        circle.stroke()
        // 中间的 x:两道对角线,长短照圆的内切方算
        let inset = diameter * 0.28
        let box = NSRect(x: (bounds.width - diameter) / 2 + inset, y: (bounds.height - diameter) / 2 + inset,
                         width: diameter - inset * 2, height: diameter - inset * 2)
        let path = NSBezierPath()
        path.move(to: NSPoint(x: box.minX, y: box.minY))
        path.line(to: NSPoint(x: box.maxX, y: box.maxY))
        path.move(to: NSPoint(x: box.minX, y: box.maxY))
        path.line(to: NSPoint(x: box.maxX, y: box.minY))
        path.lineWidth = 1.5
        path.lineCapStyle = .round
        NSColor.white.withAlphaComponent(InkAlpha.markerLabel).setStroke()
        path.stroke()
    }

    override func mouseEntered(with event: NSEvent) { hovering = true; needsDisplay = true }

    override func mouseExited(with event: NSEvent) { hovering = false; needsDisplay = true }

    override func mouseDown(with event: NSEvent) { pressed = true; needsDisplay = true }

    override func mouseUp(with event: NSEvent) {
        defer { pressed = false; needsDisplay = true }
        let point = convert(event.locationInWindow, from: nil)
        guard let circle = hitCircle(), circle.contains(point) else { return } // 拖出去松开的不算
        onRemove?()
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true } // 覆盖窗同款:第一下就点得到

    /// 读屏:按钮,「移除第 N 处指向」(N 是序号)
    override func accessibilityLabel() -> String? { label }
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .button }

    /// 钮内的圆(点击判定用)
    private func hitCircle() -> NSRect? {
        let diameter = min(bounds.width, bounds.height)
        guard diameter > 0 else { return nil }
        return NSRect(x: (bounds.width - diameter) / 2, y: (bounds.height - diameter) / 2, width: diameter, height: diameter)
    }
}
