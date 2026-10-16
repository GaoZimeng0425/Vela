// PROTOTYPE(票 08 gDetect 手感原型)——throwaway
// 全屏透明覆盖窗 + 光标轨迹即画;圈=闭合瞬间青色封口+编号,涂鸦=识别即高亮。
// ESC 退出 · C 清除笔迹 · 命令行参数可调阈值(手感调优用)
import AppKit
import GestureCore
import Foundation

// MARK: - CLI 参数(手感调优)

var cfg = GestureDetector.Config()
var args = Array(CommandLine.arguments.dropFirst())
while let flag = args.first {
    args.removeFirst()
    func val() -> Double { args.isEmpty ? 0 : Double(args.removeFirst()) ?? 0 }
    switch flag {
    case "--decimate": cfg.decimatePx = val()
    case "--cooldown": cfg.cooldownMs = val()
    case "--tol-frac": cfg.closeTolFrac = val()
    case "--tol-min": cfg.closeTolMin = val()
    case "--close-rad": cfg.closeRad = val()
    case "--sharp-rad": cfg.sharpRad = val()
    case "--diag-min": cfg.diagMin = val()
    default: break
    }
}

// MARK: - 覆盖窗

@MainActor
final class OverlayWindow: NSWindow {
    override var canBecomeKey: Bool { true }
}

@MainActor
final class OverlayView: NSView {
    var detector = GestureDetector()
    var trail: [GPoint] = []                 // 活动拖尾(3s 时间衰减,强度按三次方)
    var strokes: [(gesture: Gesture, at: Double)] = []  // 已识别笔划(最多 8)
    var rejected: (gesture: Gesture, at: Double)?       // 超限拒绝(红)
    var lastFeedback = ""
    var lastFeedbackAt = 0.0
    let inkColor = NSColor(calibratedHue: 214.0 / 360.0, saturation: 1.0, brightness: 0.72, alpha: 1)

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .activeAlways, .inVisibleRect],
            owner: self
        ))
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private func handle(_ event: NSEvent) {
        let loc = convert(event.locationInWindow, from: nil)
        let t = CACurrentMediaTime() * 1000

        if event.type == .leftMouseDown || event.type == .rightMouseDown {
            detector.pointerDown()  // 拖拽清缓冲
            trail.removeAll()
            return
        }

        trail.append(GPoint(x: loc.x, y: loc.y, t: t))
        trail.removeAll { $0.t < t - 3000 }

        if let g = detector.feed(x: loc.x, y: loc.y, t: t) {
            if g.kind == .circle {
                lastFeedback = String(format: "circle 中心(%.0f,%.0f) %.0f×%.0f", g.centerX, g.centerY, g.width, g.height)
            } else {
                lastFeedback = String(format: "scribble 中心(%.0f,%.0f) %.0f×%.0f", g.centerX, g.centerY, g.width, g.height)
            }
            lastFeedbackAt = t
            if strokes.count >= 8 {
                rejected = (g, t)   // 超限:红墨重描,不落笔(对齐原版 MAX_GESTURE_SHOTS=8)
                strokes.removeFirst()
            }
            strokes.append((g, t))
            NSSound.beep()
        }
        needsDisplay = true
    }

    override func mouseMoved(with event: NSEvent) { handle(event) }
    override func mouseDragged(with event: NSEvent) { handle(event) }

    override func keyDown(with event: NSEvent) {
        switch event.charactersIgnoringModifiers {
        case "\u{1b}": NSApp.terminate(nil)
        case "c", "C":
            strokes.removeAll()
            trail.removeAll()
            rejected = nil
            needsDisplay = true
        default: super.keyDown(with: event)
        }
    }

    // MARK: 绘制

    override func draw(_ dirtyRect: NSRect) {
        let t = CACurrentMediaTime() * 1000

        // 活动拖尾:按时间三次方衰减的彗尾
        NSColor.clear.setFill()
        __NSRectFillUsingOperation(bounds, .sourceOver)
        if trail.count >= 2 {
            let path = NSBezierPath()
            path.move(to: CGPoint(x: trail[0].x, y: trail[0].y))
            for i in 1..<trail.count {
                path.line(to: CGPoint(x: trail[i].x, y: trail[i].y))
            }
            // 分段画以实现按时间衰减(近似:整条按最老点强度;原型够用)
            let strength = trail.compactMap { 1 - (t - $0.t) / 3000 }.max() ?? 0
            inkColor.withAlphaComponent(max(0, strength) * max(0, strength) * max(0, strength) * 0.8).setStroke()
            path.lineWidth = 4
            path.lineCapStyle = .round
            path.lineJoinStyle = .round
            path.stroke()
        }

        // 已识别笔划:圈=封口,涂鸦=开放
        for (idx, entry) in strokes.enumerated() {
            let age = t - entry.at
            let alpha = age > 6000 ? max(0, 1 - (age - 6000) / 3000) : 1  // 6s 后 3s 淡出
            drawStroke(entry.gesture, number: idx + 1, color: inkColor, alpha: alpha)
        }
        if let rej = rejected {
            let age = t - rej.at
            if age < 1250 {
                let red = NSColor(calibratedHue: 4.0 / 360.0, saturation: 1.0, brightness: 0.95, alpha: 1)
                drawStroke(rej.gesture, number: nil, color: red, alpha: max(0, 1 - age / 1250))
            }
        }

        // 底部状态条
        let hint = "画圈=圈选(闭合即触发) · 快速涂抹=涂鸦 · ESC 退出 · C 清除 · decimate=\(cfg.decimatePx) cooldown=\(cfg.cooldownMs) tol-frac=\(cfg.closeTolFrac)"
        drawText(hint, at: NSPoint(x: 24, y: 20), size: 13, color: .white.withAlphaComponent(0.85), bg: .black.withAlphaComponent(0.45))
        if t - lastFeedbackAt < 2500, !lastFeedback.isEmpty {
            drawText("✓ " + lastFeedback, at: NSPoint(x: 24, y: 46), size: 14, color: inkColor, bg: .black.withAlphaComponent(0.55))
        }
        drawText("点数 \(detector.points.count)/\(cfg.maxPoints) · 已识别 \(strokes.count)/8",
                 at: NSPoint(x: bounds.width - 320, y: 20), size: 12, color: .white.withAlphaComponent(0.7), bg: .black.withAlphaComponent(0.4))
    }

    private func drawStroke(_ g: Gesture, number: Int?, color: NSColor, alpha: Double) {
        guard g.points.count >= 2 else { return }
        let path = NSBezierPath()
        path.move(to: CGPoint(x: g.points[0].x, y: g.points[0].y))
        // 中点二次平滑(对齐原版渲染)
        let pts = g.points
        for i in 1..<(pts.count - 1) {
            let mx = (pts[i].x + pts[i + 1].x) / 2
            let my = (pts[i].y + pts[i + 1].y) / 2
            path.curve(to: CGPoint(x: mx, y: my),
                       controlPoint1: CGPoint(x: pts[i].x, y: pts[i].y),
                       controlPoint2: CGPoint(x: pts[i].x, y: pts[i].y))
        }
        path.line(to: CGPoint(x: pts[pts.count - 1].x, y: pts[pts.count - 1].y))
        if g.kind == .circle { path.close() }  // 圈必须封口

        color.withAlphaComponent(alpha * 0.18).setStroke()
        path.lineWidth = 14
        path.lineCapStyle = .round
        path.lineJoinStyle = .round
        path.stroke()
        color.withAlphaComponent(alpha * 0.9).setStroke()
        path.lineWidth = 5
        path.stroke()

        // badge:圈选编号烙在笔划左上角(对齐原版语义)
        if let n = number {
            let r: CGFloat = 16
            let cx = CGFloat(g.minX + 10), cy = CGFloat(g.minY + g.height - 10)
            let badge = NSBezierPath(ovalIn: NSRect(x: cx - r, y: cy - r, width: r * 2, height: r * 2))
            color.withAlphaComponent(alpha).setFill()
            badge.fill()
            drawText("\(n)", at: NSPoint(x: cx - 5, y: cy - 8), size: 15, color: .white, bg: nil)
        }
    }

    private func drawText(_ s: String, at p: NSPoint, size: CGFloat, color: NSColor, bg: NSColor?) {
        let attr: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: size, weight: .medium),
            .foregroundColor: color,
        ]
        let str = NSAttributedString(string: s, attributes: attr)
        let sz = str.size()
        if let bg {
            bg.setFill()
            NSBezierPath(roundedRect: NSRect(x: p.x - 8, y: p.y - 4, width: sz.width + 16, height: sz.height + 8), xRadius: 6, yRadius: 6).fill()
        }
        str.draw(at: p)
    }
}

// MARK: - 启动

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    var window: OverlayWindow?
    var overlayView: OverlayView?
    var statusItem: NSStatusItem?
    var escMonitors: [Any] = []

    func applicationDidFinishLaunching(_ note: Notification) {
        // 覆盖「鼠标当前所在的屏」(而非 main 屏——启动终端常在另一块屏上)
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
        guard let screen else { return }
        cfg.maxDiag = Foundation.hypot(Double(screen.frame.width), Double(screen.frame.height))
        let view = OverlayView(frame: screen.frame)
        view.detector = GestureDetector(config: cfg)
        overlayView = view

        let w = OverlayWindow(
            contentRect: screen.frame,
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        w.isOpaque = false
        w.backgroundColor = .clear
        w.level = .screenSaver
        w.ignoresMouseEvents = false
        w.acceptsMouseMovedEvents = true
        w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        w.contentView = view
        w.makeKeyAndOrderFront(nil)
        window = w
        NSApp.activate(ignoringOtherApps: true)

        // 菜单栏常驻退出入口(窗口失焦时 ESC 不可靠,这里永远可达)
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.title = "✋"
        let menu = NSMenu()
        menu.addItem(withTitle: "清屏 (C)", action: #selector(clearStrokes), keyEquivalent: "c")
        menu.addItem(.separator())
        menu.addItem(withTitle: "退出 (ESC)", action: #selector(quit), keyEquivalent: "\u{1b}")
        item.menu = menu
        statusItem = item

        // ESC 全局监听(同 gesture-capture:覆盖窗未激活时本地 keyDown 收不到)
        escMonitors.append(NSEvent.addLocalMonitorForEvents(matching: .keyDown) { e in
            if e.keyCode == 53 { NSApp.terminate(nil) }
            return e
        })
        if let global = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { e in
            if e.keyCode == 53 { NSApp.terminate(nil) }
        } {
            escMonitors.append(global)
        }

        print("手势覆盖窗已启动(屏 \(Int(screen.frame.width))×\(Int(screen.frame.height)) @\(Int(screen.frame.origin.x)),\(Int(screen.frame.origin.y)))。画圈/涂抹试试;菜单栏 ✋ 或 ESC 退出。")
    }

    @objc func clearStrokes() {
        overlayView?.strokes.removeAll()
        overlayView?.trail.removeAll()
        overlayView?.rejected = nil
        overlayView?.needsDisplay = true
    }

    @objc func quit() {
        NSApp.terminate(nil)
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
