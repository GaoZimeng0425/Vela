import Testing
import AppKit
@testable import StatusSurface

/// 菜单栏常驻图标:模板图才会被系统按菜单栏明暗自动上色;要落在状态项的高度里;画出来是一块实心的帆。
@MainActor
struct MenuBarSailTests {
    @Test func isTemplate() {
        #expect(MenuBarSail.image.isTemplate)
    }

    @Test func fitsMenuBarItem() {
        let size = MenuBarSail.image.size
        #expect(size.width > 0 && size.width <= 22)
        #expect(size.height > 0 && size.height <= 22)
    }

    @Test func drawsSolidSail() throws {
        let points: CGFloat = 18
        let side = Int(points) * 2   // 2x
        let rep = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        rep.size = NSSize(width: points, height: points)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        MenuBarSail.image.draw(in: NSRect(x: 0, y: 0, width: points, height: points))
        NSGraphicsContext.restoreGraphicsState()

        var solid = 0
        for y in 0..<side {
            for x in 0..<side where (rep.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.5 { solid += 1 }
        }
        // 空白(约 0)与整块(约 1)都不对:帆大约占一半
        let coverage = Double(solid) / Double(side * side)
        #expect(coverage > 0.25 && coverage < 0.75)
    }
}
