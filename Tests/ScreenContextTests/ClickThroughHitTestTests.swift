import CoreGraphics
import Foundation
import Testing
@testable import ScreenContext

/// 「这个点上盖着谁家的窗口」(坐标点击定向、语义点击用):自家的覆盖窗登记成「对点击不存在」后越过,
/// 没登记的自家窗口照旧挡住。喂合成的窗口清单,不查真窗口
struct ClickThroughHitTestTests {
    private let selfPID = ProcessInfo.processInfo.processIdentifier
    private let point = CGPoint(x: 100, y: 100)

    /// 一条窗口清单记录:盖住 (0,0)–(1000,800) 的一个窗口。数值照系统的写法给 NSNumber
    private func window(pid: pid_t, number: UInt32, layer: Int) -> [String: Any] {
        [
            kCGWindowOwnerPID as String: NSNumber(value: pid),
            kCGWindowAlpha as String: 1.0,
            kCGWindowBounds as String: NSDictionary(dictionary: CGRect(x: 0, y: 0, width: 1000, height: 800).dictionaryRepresentation),
            kCGWindowNumber as String: NSNumber(value: number),
            kCGWindowLayer as String: layer,
        ]
    }

    @Test("坐标点击那条路:登记过的自家覆盖窗越过,报它下面的窗口;没登记的自家窗口照旧挡住")
    func registeredOverlayIsSkipped() {
        let list = [window(pid: selfPID, number: 42, layer: 3), window(pid: 999, number: 7, layer: 0)]
        #expect(LivePointHitTest.topmostForeignPID(at: point, in: list, selfWindowBlocks: true, clickThrough: [42]) == 999)
        #expect(LivePointHitTest.topmostForeignPID(at: point, in: list, selfWindowBlocks: true, clickThrough: []) == nil)
    }

    @Test("越过覆盖窗之后盖住的是浮动层(菜单栏之类)或什么都没有:还是 nil,不越过它去钉下面的")
    func floatingLayerStillStops() {
        let overlay = window(pid: selfPID, number: 42, layer: 3)
        #expect(LivePointHitTest.topmostForeignPID(
            at: point, in: [overlay, window(pid: 999, number: 7, layer: 25)], selfWindowBlocks: true, clickThrough: [42]) == nil)
        #expect(LivePointHitTest.topmostForeignPID(at: point, in: [overlay], selfWindowBlocks: true, clickThrough: [42]) == nil)
    }

    @Test("指点那条路本来就越过自家窗口,不看登记表")
    func pointingPathUnchanged() {
        let list = [window(pid: selfPID, number: 42, layer: 3), window(pid: 999, number: 7, layer: 0)]
        #expect(LivePointHitTest.topmostForeignPID(at: point, in: list, selfWindowBlocks: false, clickThrough: []) == 999)
    }
}
