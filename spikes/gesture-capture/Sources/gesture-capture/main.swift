// PROTOTYPE(票 10 冻结截图管线)——throwaway
// 圈一下 → 排除自身覆盖窗的干净帧 → 按被圈窗口(重叠多数投票)裁剪,识别不到按圈选框+140px
// → 手势墨迹合成 + badge 烘角 → /tmp/voiceos-gesture-capture-N.jpg
// 画布操作同 08:移动即画,ESC/菜单栏 ✋ 退出,C 清屏;涂抹=撤销最近一笔。
import AppKit
import GestureCore
import ScreenCaptureKit
import ImageIO
import UniformTypeIdentifiers

// MARK: - 冻结管线

enum FreezePipeline {
    struct CaptureResult {
        let url: URL
        let badge: Int
        let note: String
    }

    /// 一次一拍:圈闭合瞬间排除自身窗口截干净帧(帧年龄≈0;常驻热帧缓存是真版机制,见票面)
    @MainActor
    static func capture(
        gesture: Gesture, badge: Int, screen: NSScreen
    ) async -> CaptureResult? {
        guard gesture.kind == .circle else { return nil }
        let screenH = screen.frame.height

        do {
            let content = try await SCShareableContent.current
            // 由 deviceID 定位覆盖窗所在屏的 SCDisplay
            guard let deviceID = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID,
                  let display = content.displays.first(where: { $0.displayID == deviceID })
            else { return nil }
            // 排除本进程窗口(覆盖窗的墨迹不进干净帧;墨迹后面单独合成)
            let ownPID = NSRunningApplication.current.processIdentifier
            let ownApps = content.applications.filter { $0.processID == ownPID }
            let filter = SCContentFilter(display: display, excludingApplications: ownApps, exceptingWindows: [])
            let config = SCStreamConfiguration()
            config.showsCursor = false
            let cg = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)

            let scale = Double(cg.width) / display.frame.width
            let dispOrigin = display.frame.origin  // 全局左上原点

            // 视图坐标(屏内左下原点)→ 屏内左上原点(点)
            func topLeft(_ p: GPoint) -> CGPoint {
                CGPoint(x: p.x, y: screenH - p.y)
            }
            // 圈选框(左上原点点坐标)
            let gMinX = gesture.minX, gMaxX = gesture.minX + gesture.width
            let gTopY = screenH - (gesture.minY + gesture.height), gBotY = screenH - gesture.minY
            let circleRect = CGRect(x: gMinX, y: gTopY, width: gMaxX - gMinX, height: gBotY - gTopY)

            // 窗口识别:与圈选框重叠占圈面积比例最高者(重叠多数投票的几何简化)
            var best: (rect: CGRect, name: String)?
            var bestScore = 0.0
            for w in content.windows where w.isOnScreen && w.windowLayer == 0 {
                guard !w.frame.isEmpty else { continue }
                let local = CGRect(
                    x: w.frame.minX - dispOrigin.x, y: w.frame.minY - dispOrigin.y,
                    width: w.frame.width, height: w.frame.height
                )
                let inter = local.intersection(circleRect)
                guard !inter.isNull, circleRect.width > 0, circleRect.height > 0 else { continue }
                let score = inter.width * inter.height / (circleRect.width * circleRect.height)
                if score > bestScore {
                    bestScore = score
                    best = (local, w.title ?? w.owningApplication?.applicationName ?? "?")
                }
            }

            // 裁剪框:命中窗口(≥0.5 圈面积)用窗口边界,否则圈选框+140px;钳到屏内
            let pad: CGFloat = 140
            let cropRect: CGRect
            var note: String
            if let hit = best, bestScore >= 0.5 {
                cropRect = hit.rect.intersection(CGRect(x: 0, y: 0, width: screen.frame.width, height: screenH))
                note = "窗口「\(hit.name)」裁剪"
            } else {
                cropRect = circleRect.insetBy(dx: -pad, dy: -pad)
                    .intersection(CGRect(x: 0, y: 0, width: screen.frame.width, height: screenH))
                note = "无窗口命中,+140px 边距裁剪"
            }
            guard cropRect.width > 10, cropRect.height > 10 else { return nil }

            // 几何调试输出(对齐问题量化用)
            print(String(format: "[freeze] scale=%.2f circle=(%.0f,%.0f %.0fx%.0f) win=%@ score=%.2f winRect=%@ crop=(%.0f,%.0f %.0fx%.0f)",
                         scale, circleRect.minX, circleRect.minY, circleRect.width, circleRect.height,
                         best?.name ?? "nil", bestScore,
                         best.map { String(format: "(%.0f,%.0f %.0fx%.0f)", $0.rect.minX, $0.rect.minY, $0.rect.width, $0.rect.height) } ?? "nil",
                         cropRect.minX, cropRect.minY, cropRect.width, cropRect.height))

            let cropPx = CGRect(
                x: cropRect.minX * scale, y: cropRect.minY * scale,
                width: cropRect.width * scale, height: cropRect.height * scale
            )
            guard let clean = cg.cropping(to: cropPx.integral) else { return nil }

            // 合成:干净裁剪 + 墨迹(封口圈)+ badge
            let outW = clean.width, outH = clean.height
            guard let ctx = CGContext(
                data: nil, width: outW, height: outH, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return nil }
            ctx.interpolationQuality = CGInterpolationQuality.high
            // CGContext 原点在左下、CGImage 直接画即正立(实测验证,勿加翻转);
            // 墨迹/badge 统一用「y_up = outH - y_topdown」换算,不用 CTM 翻转
            ctx.draw(clean, in: CGRect(x: 0, y: 0, width: outW, height: outH))

            // 墨迹:手势点 → 裁剪框内像素坐标(左下原点)
            let inkColor = CGColor(srgbRed: 0.23, green: 0.56, blue: 1.0, alpha: 1)
            let path = CGMutablePath()
            let pts = gesture.points
            func px(_ p: GPoint) -> CGPoint {
                let tl = topLeft(p)
                return CGPoint(
                    x: (tl.x - cropRect.minX) * scale,
                    y: CGFloat(outH) - (tl.y - cropRect.minY) * scale
                )
            }
            path.move(to: px(pts[0]))
            for i in 1..<pts.count { path.addLine(to: px(pts[i])) }
            path.closeSubpath()  // 圈必须封口
            let passes: [(CGFloat, CGFloat)] = [(14.0 * scale, 0.18), (5.0 * scale, 0.9)]
            for (width, alpha) in passes {
                ctx.setLineWidth(width)
                ctx.setLineCap(.round)
                ctx.setLineJoin(.round)
                ctx.setStrokeColor(inkColor.copy(alpha: alpha)!)
                ctx.addPath(path)
                ctx.strokePath()
            }

            // badge:整体(蓝圆片+白数字)先渲染成小图再一次性画到左上角,
            // 避免在翻转过的 CGContext 里直接画文字的坐标系混乱
            let r: CGFloat = max(26, min(52, CGFloat(outW) * 0.06))
            let badgeSize = CGSize(width: r * 2 + 8, height: r * 2 + 8)
            let badgeImage = NSImage(size: badgeSize)
            badgeImage.lockFocus()
            NSColor(calibratedHue: 214.0 / 360.0, saturation: 1.0, brightness: 0.72, alpha: 1).setFill()
            NSBezierPath(ovalIn: NSRect(x: 4, y: 4, width: r * 2, height: r * 2)).fill()
            let str = NSAttributedString(string: "\(badge)", attributes: [
                .font: NSFont.systemFont(ofSize: r * 1.1, weight: .bold),
                .foregroundColor: NSColor.white,
            ])
            let sz = str.size()
            str.draw(at: NSPoint(x: (badgeSize.width - sz.width) / 2, y: (badgeSize.height - sz.height) / 2))
            badgeImage.unlockFocus()
            guard let badgeCG = badgeImage.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
            // 左上角 = 左下原点坐标里的 x 小、y 大
            ctx.draw(badgeCG, in: CGRect(
                x: r * 0.9,
                y: CGFloat(outH) - r * 0.9 - badgeSize.height,
                width: badgeSize.width, height: badgeSize.height
            ))

            guard let composited = ctx.makeImage() else { return nil }
            let url = URL(fileURLWithPath: "/tmp/voiceos-gesture-capture-\(badge).jpg")
            guard let dest = CGImageDestinationCreateWithURL(
                url as CFURL, UTType.jpeg.identifier as CFString, 1, nil
            ) else { return nil }
            CGImageDestinationAddImage(dest, composited, [
                kCGImageDestinationLossyCompressionQuality: NSNumber(value: 0.92),
            ] as CFDictionary)
            guard CGImageDestinationFinalize(dest) else { return nil }
            return CaptureResult(url: url, badge: badge, note: note)
        } catch {
            print("冻结管线失败: \(error)")
            return nil
        }
    }
}

// MARK: - 覆盖窗(基于 08 的视图,圈命中即触发冻结管线)

@MainActor
final class OverlayWindow: NSWindow {
    override var canBecomeKey: Bool { true }
}

@MainActor
final class OverlayView: NSView {
    var detector = GestureDetector()
    var trail: [GPoint] = []
    var strokes: [(gesture: Gesture, at: Double)] = []
    var lastFeedback = ""
    var lastFeedbackAt = 0.0
    var screen: NSScreen?
    let inkColor = NSColor(calibratedHue: 214.0 / 360.0, saturation: 1.0, brightness: 0.72, alpha: 1)

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseMoved, .activeAlways, .inVisibleRect], owner: self))
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private func handle(_ event: NSEvent) {
        let loc = convert(event.locationInWindow, from: nil)
        let t = CACurrentMediaTime() * 1000
        if event.type == .leftMouseDown || event.type == .rightMouseDown {
            detector.pointerDown()
            trail.removeAll()
            return
        }
        trail.append(GPoint(x: loc.x, y: loc.y, t: t))
        trail.removeAll { $0.t < t - 3000 }

        if let g = detector.feed(x: loc.x, y: loc.y, t: t) {
            if g.kind == .scribble {
                // 涂抹 = 撤销最近一笔
                if !strokes.isEmpty { strokes.removeLast() }
                lastFeedback = "已撤销最近一笔(\(strokes.count) 笔剩余)"
                lastFeedbackAt = t
            } else {
                strokes.append((g, t))
                lastFeedback = "圈选命中,冻结中…"
                lastFeedbackAt = t
                let badge = strokes.count
                let screen = self.screen
                Task { @MainActor in
                    if let result = await FreezePipeline.capture(gesture: g, badge: badge, screen: screen ?? NSScreen.main!) {
                        self.lastFeedback = "✓ badge \(result.badge) 已存 \(result.url.lastPathComponent)(\(result.note))"
                        self.lastFeedbackAt = CACurrentMediaTime() * 1000
                        self.needsDisplay = true
                    }
                }
            }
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
            strokes.removeAll(); trail.removeAll(); needsDisplay = true
        default: super.keyDown(with: event)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let t = CACurrentMediaTime() * 1000
        NSColor.clear.setFill()
        __NSRectFillUsingOperation(bounds, .sourceOver)

        if trail.count >= 2 {
            let path = NSBezierPath()
            path.move(to: CGPoint(x: trail[0].x, y: trail[0].y))
            for i in 1..<trail.count { path.line(to: CGPoint(x: trail[i].x, y: trail[i].y)) }
            let s = max(0, (trail.compactMap { 1 - (t - $0.t) / 3000 }.max() ?? 0))
            inkColor.withAlphaComponent(s * s * s * 0.8).setStroke()
            path.lineWidth = 4
            path.lineCapStyle = .round
            path.lineJoinStyle = .round
            path.stroke()
        }

        for (idx, entry) in strokes.enumerated() {
            let age = t - entry.at
            let alpha = age > 6000 ? max(0, 1 - (age - 6000) / 3000) : 1
            drawStroke(entry.gesture, number: idx + 1, alpha: alpha)
        }

        drawText("画圈=冻结截图 · 涂抹=撤销 · ESC 退出 · C 清屏(产物 /tmp/voiceos-gesture-capture-N.jpg)",
                 at: NSPoint(x: 24, y: 20), size: 13, color: .white.withAlphaComponent(0.85), bg: .black.withAlphaComponent(0.45))
        if t - lastFeedbackAt < 4000, !lastFeedback.isEmpty {
            drawText(lastFeedback, at: NSPoint(x: 24, y: 46), size: 14, color: inkColor, bg: .black.withAlphaComponent(0.55))
        }
    }

    private func drawStroke(_ g: Gesture, number: Int?, alpha: Double) {
        guard g.points.count >= 2 else { return }
        let pts = g.points
        let path = NSBezierPath()
        path.move(to: CGPoint(x: pts[0].x, y: pts[0].y))
        for i in 1..<pts.count { path.line(to: CGPoint(x: pts[i].x, y: pts[i].y)) }
        if g.kind == .circle { path.close() }
        inkColor.withAlphaComponent(alpha * 0.18).setStroke()
        path.lineWidth = 14; path.lineCapStyle = .round; path.lineJoinStyle = .round; path.stroke()
        inkColor.withAlphaComponent(alpha * 0.9).setStroke()
        path.lineWidth = 5; path.stroke()
        if let n = number {
            let r: CGFloat = 16
            let cx = CGFloat(g.minX + 10), cy = CGFloat(g.minY + g.height - 10)
            inkColor.withAlphaComponent(alpha).setFill()
            NSBezierPath(ovalIn: NSRect(x: cx - r, y: cy - r, width: r * 2, height: r * 2)).fill()
            drawText("\(n)", at: NSPoint(x: cx - 5, y: cy - 8), size: 15, color: .white, bg: nil)
        }
    }

    private func drawText(_ s: String, at p: NSPoint, size: CGFloat, color: NSColor, bg: NSColor?) {
        let attr: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: size, weight: .medium), .foregroundColor: color,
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
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
        guard let screen else { return }
        let view = OverlayView(frame: screen.frame)
        view.screen = screen

        let w = OverlayWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
        w.isOpaque = false
        w.backgroundColor = .clear
        w.level = .screenSaver
        w.ignoresMouseEvents = false
        w.acceptsMouseMovedEvents = true
        w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        w.contentView = view
        w.makeKeyAndOrderFront(nil)
        window = w
        overlayView = view
        NSApp.activate(ignoringOtherApps: true)

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.title = "📸"
        let menu = NSMenu()
        menu.addItem(withTitle: "退出", action: #selector(quit), keyEquivalent: "q")
        item.menu = menu
        statusItem = item

        // ESC 全局监听:覆盖窗从未激活时(纯鼠标画圈不打断原 app),本地 keyDown 收不到;
        // 全局 monitor 靠宿主终端的「设备控制和数据访问」权限兜底,本地 monitor 覆盖已激活的情况
        escMonitors.append(NSEvent.addLocalMonitorForEvents(matching: .keyDown) { e in
            if e.keyCode == 53 { NSApp.terminate(nil) }
            return e
        })
        if let global = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { e in
            if e.keyCode == 53 { NSApp.terminate(nil) }
        } {
            escMonitors.append(global)
        }

        print("冻结管线已启动。画个圈试试(需要「录屏与系统录音」权限,首次会弹授权);产物在 /tmp/。")
    }

    @objc func quit() { NSApp.terminate(nil) }
}

// MARK: - 自测模式(--selftest):合成椭圆手势过真实检测器,不开覆盖窗
// 供 agent 自验坐标对齐:circle/crop/winRect 打进控制台,JPEG 写 /tmp/…-99.jpg

@MainActor
final class SelftestDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ note: Notification) {
        Task { @MainActor in
            let screen = NSScreen.main!
            let w = screen.frame.width, h = screen.frame.height
            let cx = w * 0.5, cy = h * 0.5
            let rx = min(w, h) * 0.22, ry = min(w, h) * 0.15
            var detector = GestureDetector()
            var gesture: Gesture?
            let t0 = CACurrentMediaTime() * 1000
            let n = 64
            for i in 0...n {
                let a = Double(i) / Double(n) * 2 * .pi
                let x = cx + rx * cos(a), y = cy + ry * sin(a)
                if let g = detector.feed(x: x, y: y, t: t0 + Double(i) * 22) { gesture = g }
            }
            guard let g = gesture, g.kind == .circle else {
                print("[selftest] 圈未识别"); NSApp.terminate(nil); return
            }
            if let r = await FreezePipeline.capture(gesture: g, badge: 99, screen: screen) {
                print("[selftest] OK \(r.url.path)(\(r.note))")
            } else {
                print("[selftest] capture 返回 nil")
            }
            NSApp.terminate(nil)
        }
    }
}

let selftest = CommandLine.arguments.contains("--selftest")
let app = NSApplication.shared
let delegate: any NSApplicationDelegate = selftest ? SelftestDelegate() : AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
