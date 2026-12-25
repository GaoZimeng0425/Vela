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

    private func window(_ pid: pid_t, number: CGWindowID, layer: Int = 0, alpha: Double = 1,
                        name: String = "某应用") -> [String: Any] {
        [kCGWindowOwnerPID as String: pid, kCGWindowOwnerName as String: name, kCGWindowNumber as String: number, kCGWindowLayer as String: layer,
         kCGWindowAlpha as String: alpha, kCGWindowBounds as String: CGRect(x: 0, y: 0, width: 100, height: 100).dictionaryRepresentation]
    }

    @Test("只认目标自己的窗口:菜单栏也不整条放行,自家哪一层都拒")
    func menuBarAdmitted() {
        func admits(_ pid: pid_t, layer: Int, name: String, target: pid_t = 7) -> Bool {
            let top = PidWindows.topOwner(at: CGPoint(x: 10, y: 10),
                                          in: [window(pid, number: 1, layer: layer, name: name), window(target, number: 2)],
                                          clickThrough: [])
            return top?.admitsClick(for: target) ?? false
        }
        #expect(Int(CGWindowLevelForKey(.mainMenuWindow)) == 24)
        #expect(TopWindow(pid: 1, layer: 24, ownerName: "Window Server").isMenuBar)
        #expect(!TopWindow(pid: 1, layer: 24, ownerName: "别的应用").isMenuBar)
        #expect(!TopWindow(pid: 1, layer: 25, ownerName: "Window Server").isMenuBar)
        #expect(!admits(1, layer: 24, name: "Window Server")) // 菜单栏另看落点在不在目标的菜单项上
        #expect(admits(7, layer: 0, name: "某应用"))
        #expect(!admits(own, layer: 24, name: "Vela"))
        #expect(!admits(own, layer: 25, name: "Vela"))
        #expect(!admits(own, layer: 24, name: "Window Server"))
        #expect(!admits(own, layer: 0, name: "Vela", target: own))
        #expect(!admits(8, layer: 25, name: "别的应用"))
        #expect(!admits(8, layer: 24, name: "别的应用"))
        #expect(!admits(2, layer: 20, name: "Dock"))
        for layer in [0, 23, 25, 101] { #expect(!admits(1, layer: layer, name: "Window Server")) }
    }

    @Test("最上层不限层级,自家浮窗也算挡住;看不见的与点击穿过的越过")
    func topOwner() {
        let point = CGPoint(x: 10, y: 10)
        func top(_ windows: [[String: Any]], through: Set<CGWindowID> = []) -> pid_t? {
            PidWindows.topOwner(at: point, in: windows, clickThrough: through)?.pid
        }
        #expect(top([window(own, number: 1, layer: 25), window(7, number: 2)]) == own)
        #expect(top([window(8, number: 1, alpha: 0), window(7, number: 2)]) == 7)
        #expect(top([window(own, number: 1), window(7, number: 2)], through: [1]) == 7)
        #expect(PidWindows.topOwner(at: CGPoint(x: 500, y: 1), in: [window(7, number: 1)], clickThrough: []) == nil)
    }
}
