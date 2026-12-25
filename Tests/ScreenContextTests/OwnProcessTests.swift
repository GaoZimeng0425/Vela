import AgentCore
import ApplicationServices
import CoreGraphics
import Foundation
import Testing
@testable import ScreenContext

/// Vela 自己一律不让操作、不单独截;真鼠标落点按最上层窗口判
@Suite("自身进程与最上层窗口", .timeLimit(.minutes(1)))
struct OwnProcessTests {
    private let own = ProcessInfo.processInfo.processIdentifier

    @Test("自身进程的句柄不按、不聚焦;不单独截自己")
    func handleAndCapture() {
        let handle = AXElementHandle(element: AXUIElementCreateApplication(own), pid: own, summary: "放行", isTextInput: false)
        #expect(handle.press() == .unsupported)
        #expect(!handle.focus())
        #expect(!ScreenCaptureKitCapturer.mayCapture(app: own))
        #expect(ScreenCaptureKitCapturer.mayCapture(app: 1))
    }

    private func window(_ pid: pid_t, number: CGWindowID, layer: Int = 0, alpha: Double = 1) -> [String: Any] {
        [kCGWindowOwnerPID as String: pid, kCGWindowNumber as String: number, kCGWindowLayer as String: layer,
         kCGWindowAlpha as String: alpha, kCGWindowBounds as String: CGRect(x: 0, y: 0, width: 100, height: 100).dictionaryRepresentation]
    }

    @Test("最上层不限层级,自家浮窗也算挡住;看不见的与点击穿过的越过")
    func topOwner() {
        let point = CGPoint(x: 10, y: 10)
        func top(_ windows: [[String: Any]], through: Set<CGWindowID> = []) -> pid_t? {
            PidWindows.topOwner(at: point, in: windows, clickThrough: through)
        }
        #expect(top([window(own, number: 1, layer: 25), window(7, number: 2)]) == own)
        #expect(top([window(8, number: 1, alpha: 0), window(7, number: 2)]) == 7)
        #expect(top([window(own, number: 1), window(7, number: 2)], through: [1]) == 7)
        #expect(PidWindows.topOwner(at: CGPoint(x: 500, y: 1), in: [window(7, number: 1)], clickThrough: []) == nil)
    }
}
