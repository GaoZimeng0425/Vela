import AppKit
import Session
import StatusSurface
import Testing
@testable import Vela

/// 离屏出图自查(ADR-0019 P3;与 P2 的记忆同一条结论:玻璃材质离屏画成黑的,画在桌面内容上的
/// 笔迹与记号能离屏看,能抓到对比度问题):截图的框画在亮、暗两种底上都看得见——白线垫黑边那张方子。
/// 设 `VELA_OFFSCREEN_DIR=<目录>` 时把 PNG 落在那里供人过目,不设只做断言
@MainActor
@Suite("PointingSnapshot", .windowTurn, .timeLimit(.minutes(3)))
struct PointingSnapshotTests {
    @Test("截图的框:亮底上黑边压得住,暗底上白线提得起")
    func frameVisibleOnBrightAndDarkDesktops() throws {
        let size = NSSize(width: 400, height: 300)
        let view = try makeScreenshotView(size: size)

        let bright = try render(view, size: size, background: NSColor.white)
        let dark = try render(view, size: size, background: NSColor.black)
        if let dir = ProcessInfo.processInfo.environment["VELA_OFFSCREEN_DIR"] {
            try writePNG(bright, to: URL(fileURLWithPath: dir).appendingPathComponent("pointing-screenshot-frame-bright.png"))
            try writePNG(dark, to: URL(fileURLWithPath: dir).appendingPathComponent("pointing-screenshot-frame-dark.png"))
        }
        // 框的上边中点(屏幕点 (150,60),primaryHeight 300 时在视图的 (150,240));colorAt 按像素,位图是 2x
        let scale = 2
        let (x, y) = (Int(150.0 * Double(scale)), Int((size.height - 60) * Double(scale)))
        // 亮底:黑边把线压暗,不再接近白
        let onBright = try #require(bright.colorAt(x: x, y: y))
        #expect(brightness(onBright) < 0.85, "亮底上框线没压暗(黑边丢了?):\(onBright)")
        // 暗底:白线提亮,不再接近黑
        let onDark = try #require(dark.colorAt(x: x, y: y))
        #expect(brightness(onDark) > 0.15, "暗底上框线提不起(白线丢了?):\(onDark)")
    }

    @Test("截图手势拖到一半作废(Esc、收音结束):屏上不留框")
    func cancelledScreenshotLeavesNoFrame() throws {
        let size = NSSize(width: 400, height: 300)
        let view = try makeScreenshotView(size: size) { $0.cancelStroke() }
        let bright = try render(view, size: size, background: NSColor.white)
        if let dir = ProcessInfo.processInfo.environment["VELA_OFFSCREEN_DIR"] {
            try writePNG(bright, to: URL(fileURLWithPath: dir).appendingPathComponent("pointing-screenshot-frame-cancelled.png"))
        }
        // 作废过的松开不算数:框没进 finishedFrames,在飞的笔迹也清了——整张画布还是那张白底。
        // 每 8 个像素采一个(横竖都覆盖到框沿):画出任何东西(框、笔迹、记号)都逃不过
        for y in stride(from: 0, to: bright.pixelsHigh, by: 8) {
            for x in stride(from: 0, to: bright.pixelsWide, by: 8) {
                let color = try #require(bright.colorAt(x: x, y: y))
                #expect(brightness(color) >= 0.999, "作废的截图手势在屏上留了东西:(\(x),\(y)) \(color)")
            }
        }
    }

    @Test("工具栏:三粒胶囊横排,渲染出来是比高宽的一条")
    func toolbarRendersThreeCapsules() throws {
        let model = PointingToolbarModel()
        model.keyLabels = [.pin: "⌥1", .lasso: "⌥2", .screenshot: "⌥3"]
        model.loaded = .screenshot
        let hosting = PointingToolbarHostingView(rootView: PointingToolbarView(model: model))
        let size = hosting.fittingSize
        hosting.frame = NSRect(origin: .zero, size: size) // 不铺满画布会裁成一角
        #expect(size.width > size.height && size.width > 100) // 三粒排开的一条
        let image = try render(hosting, size: size, background: NSColor.black)
        if let dir = ProcessInfo.processInfo.environment["VELA_OFFSCREEN_DIR"] {
            try writePNG(image, to: URL(fileURLWithPath: dir).appendingPathComponent("pointing-toolbar.png"))
        }
        // 玻璃材质离屏画成黑的(已知):这里只核排版——画布上有字(白阶非零)就行
        let lit = pixels(over: 0.3, in: image)
        #expect(lit > 0, "工具栏离屏渲染出来是空的")
    }

    // MARK: - 工装

    /// 一块装填截图工具、把框拖到终点的覆盖窗视图(窗口不 orderUp,不往用户屏上盖):
    /// 拖 (100,60) → (250,240) 一笔。`beforeUp` 在松开前插一步(作废传 `cancelStroke`);
    /// 正常松开时框留在 finishedFrames
    private func makeScreenshotView(size: NSSize, beforeUp: ((PointingOverlayView) -> Void)? = nil) throws -> PointingOverlayView {
        let panel = PointingOverlay.makeWindow(frame: NSRect(origin: .zero, size: size)) as! NSPanel
        let view = PointingOverlayView(frame: NSRect(origin: .zero, size: size))
        panel.contentView = view
        view.loadedTool = { .screenshot }
        view.primaryHeight = { size.height } // 主屏高 = 画布高:屏幕点 (x,y) → 视图 (x, 高-y)
        var number = 0
        func event(_ type: NSEvent.EventType, at point: NSPoint) throws -> NSEvent {
            number += 1
            return try #require(NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: 0, windowNumber: panel.windowNumber,
                context: nil, eventNumber: number, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1))
        }
        let down = NSPoint(x: 100, y: size.height - 60) // 屏幕点 (100,60)
        let up = NSPoint(x: 250, y: size.height - 240) // 屏幕点 (250,240)
        view.mouseDown(with: try event(.leftMouseDown, at: down))
        view.mouseDragged(with: try event(.leftMouseDragged, at: NSPoint(x: down.x + 20, y: down.y - 30)))
        view.mouseDragged(with: try event(.leftMouseDragged, at: up)) // 拖到终点再松开(真手势是连着的)
        beforeUp?(view)
        view.mouseUp(with: try event(.leftMouseUp, at: up))
        return view
    }

    /// 画到 2x 位图:先铺底色,再把视图画上去(视图自身透明,底色透出来当桌面)
    private func render(_ view: NSView, size: NSSize, background: NSColor) throws -> NSBitmapImageRep {
        let scale = 2
        let rep = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(size.width) * scale, pixelsHigh: Int(size.height) * scale,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        rep.size = size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = try #require(NSGraphicsContext(bitmapImageRep: rep))
        background.setFill()
        NSBezierPath(rect: NSRect(origin: .zero, size: size)).fill()
        NSGraphicsContext.restoreGraphicsState()
        view.cacheDisplay(in: NSRect(origin: .zero, size: size), to: rep)
        return rep
    }

    private func brightness(_ color: NSColor) -> CGFloat {
        var hue: CGFloat = 0, saturation: CGFloat = 0, brightness: CGFloat = 0, alpha: CGFloat = 0
        color.usingColorSpace(.deviceRGB)?.getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: &alpha)
        return brightness * alpha // 全透明按最暗算
    }

    /// 亮度超过门槛的像素占比
    private func pixels(over threshold: Double, in rep: NSBitmapImageRep) -> Double {
        var lit = 0.0
        var total = 0.0
        for y in 0..<rep.pixelsHigh {
            for x in 0..<rep.pixelsWide {
                guard let color = rep.colorAt(x: x, y: y) else { continue }
                total += 1
                if brightness(color) > threshold { lit += 1 }
            }
        }
        return total > 0 ? lit / total : 0
    }

    private func writePNG(_ rep: NSBitmapImageRep, to url: URL) throws {
        try #require(rep.representation(using: .png, properties: [:])).write(to: url)
    }
}
