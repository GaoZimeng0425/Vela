import CoreGraphics
import Foundation
import Testing
@testable import ScreenContext

@Suite("目标应用的窗口", .timeLimit(.minutes(1)))
struct PidWindowsTests {
    private func window(_ pid: pid_t, layer: Int = 0, alpha: Double = 1) -> [String: Any] {
        [kCGWindowOwnerPID as String: pid, kCGWindowLayer as String: layer, kCGWindowAlpha as String: alpha,
         kCGWindowBounds as String: CGRect(x: 0, y: 0, width: 100, height: 100).dictionaryRepresentation]
    }

    @Test("被别的应用盖着也算;浮动层、透明、别家的不算")
    func covers() {
        let point = CGPoint(x: 10, y: 10)
        #expect(PidWindows.covers(pid: 7, point: point, in: [window(8), window(7)]))
        #expect(!PidWindows.covers(pid: 7, point: point, in: [window(8)]))
        #expect(!PidWindows.covers(pid: 7, point: point, in: [window(7, layer: 25), window(7, alpha: 0)]))
        #expect(!PidWindows.covers(pid: 7, point: CGPoint(x: 200, y: 10), in: [window(7)]))
    }
}
