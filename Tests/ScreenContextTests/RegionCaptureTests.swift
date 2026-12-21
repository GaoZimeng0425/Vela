import CoreGraphics
import Foundation
import Testing
@testable import ScreenContext

/// 指点截图的取图路(ADR-0019 P3):窗口范围、显示器帧、裁剪——都是纯几何,喂合成清单与假帧,不截真屏。
/// 真截图那条路(ScreenCaptureKit)整屏的在用、有权限护栏,这里只测几何
struct RegionCaptureTests {
    private let selfPID = ProcessInfo.processInfo.processIdentifier

    /// 一条窗口清单记录;bounds 按系统的写法给 NSDictionary
    private func window(pid: pid_t, number: UInt32, layer: Int, bounds: CGRect, alpha: Double = 1.0) -> [String: Any] {
        [
            kCGWindowOwnerPID as String: NSNumber(value: pid),
            kCGWindowAlpha as String: alpha,
            kCGWindowBounds as String: NSDictionary(dictionary: bounds.dictionaryRepresentation),
            kCGWindowNumber as String: NSNumber(value: number),
            kCGWindowLayer as String: layer,
        ]
    }

    // MARK: - 窗口范围(点一下 = 取整窗)

    @Test("该点下最上层普通窗口的范围;自家的越过(覆盖窗、工具栏都在图外),浮动层挡住就不认")
    func windowBoundsAtPoint() {
        let point = CGPoint(x: 500, y: 400)
        let underFrame = CGRect(x: 0, y: 0, width: 1000, height: 800)
        let under = window(pid: 999, number: 7, layer: 0, bounds: underFrame)
        // 自家覆盖窗盖在最上面(全屏):越过,取下面的
        let overlay = window(pid: selfPID, number: 42, layer: -1, bounds: CGRect(x: 0, y: 0, width: 2000, height: 1200))
        #expect(LivePointHitTest.topmostForeignWindowBounds(at: point, in: [overlay, under]) == underFrame)
        // 最上层是他家浮动面板(层 ≠ 0)、盖住这个点:不认,回整屏
        let floating = window(pid: 888, number: 9, layer: 3, bounds: CGRect(x: 0, y: 0, width: 1000, height: 800))
        #expect(LivePointHitTest.topmostForeignWindowBounds(at: point, in: [floating, under]) == nil)
        // 点在窗口外:没有
        #expect(LivePointHitTest.topmostForeignWindowBounds(at: CGPoint(x: 1500, y: 900), in: [under]) == nil)
        // 透明窗口(alpha 0)跳过
        let invisible = window(pid: 777, number: 11, layer: 0, bounds: underFrame, alpha: 0)
        #expect(LivePointHitTest.topmostForeignWindowBounds(at: point, in: [invisible, under]) == underFrame)
    }

    // MARK: - 显示器帧(点不到窗口就取整屏)

    @Test("包住这个点的显示器整块范围;没有就 nil(真机显示器的布局不预设,只认包含关系)")
    func displayFrameContaining() {
        let frames = allActiveDisplayFrames()
        guard let first = frames.first else {
            Issue.record("这台机器连一块活动显示器都没有"); return
        }
        let inside = CGPoint(x: first.midX, y: first.midY)
        #expect(DisplayFrames.frame(containing: inside) == first)
        let outside = CGPoint(x: first.maxX + 500_000, y: first.maxY + 500_000)
        #expect(DisplayFrames.frame(containing: outside) == nil)
    }

    private func allActiveDisplayFrames() -> [CGRect] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(16, &ids, &count) == .success else { return [] }
        return ids.prefix(Int(count)).map { CGDisplayBounds($0) }
    }

    // MARK: - 裁剪(区域图 = 显示器里相交的那一块)

    @Test("裁剪范围:相交部分换到图像像素(原点 = 显示器左上);不相交 = nil")
    func cropRectMath() {
        let display = CGRect(x: 0, y: 0, width: 1512, height: 982)
        #expect(ScreenCaptureKitCapturer.cropRect(for: CGRect(x: 100, y: 200, width: 300, height: 150), in: display)
            == CGRect(x: 100, y: 200, width: 300, height: 150))
        // 副屏(display 原点非零):减掉它的原点
        let secondary = CGRect(x: 1512, y: -300, width: 1920, height: 1080)
        #expect(ScreenCaptureKitCapturer.cropRect(for: CGRect(x: 1600, y: -100, width: 200, height: 100), in: secondary)
            == CGRect(x: 88, y: 200, width: 200, height: 100))
        // 拖出屏边:裁到屏内
        #expect(ScreenCaptureKitCapturer.cropRect(for: CGRect(x: 1400, y: 900, width: 400, height: 300), in: display)
            == CGRect(x: 1400, y: 900, width: 112, height: 82))
        // 完全不相交:没有
        #expect(ScreenCaptureKitCapturer.cropRect(for: CGRect(x: 10_000, y: 10_000, width: 50, height: 50), in: display) == nil)
    }
}
