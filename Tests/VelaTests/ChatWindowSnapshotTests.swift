import AgentCore
import AppKit
import ScreenCaptureKit
import Testing
import TestWaits
@testable import Vela

/// 对话窗口上屏留影:玻璃离屏画出来是黑的,看不出效果,得真的开窗。背后垫一扇自己的底窗(白 / 黑),只截本进程自己的窗口,
/// 走系统给本进程自截的入口(`SCShareableContent.currentProcess`),不要录屏权限。
/// 平时不跑:给了环境变量 VELA_CHAT_SHOTS(存图的目录)才开窗,窗口在屏幕右下角闪几秒、不抢焦点
@MainActor
@Suite("对话窗口上屏留影", .enabled(if: ProcessInfo.processInfo.environment["VELA_CHAT_SHOTS"] != nil), .serialized,
       .timeLimit(.minutes(2)))
struct ChatWindowSnapshotTests {
    enum Scene: String, CaseIterable { case draft, empty, command, permission, smallCommand, smallPermission }

    @Test("留影", arguments: ["white", "black"], Scene.allCases)
    func shoot(behind: String, scene: Scene) async throws {
        let directory = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["VELA_CHAT_SHOTS"]))
        let small = scene == .smallCommand || scene == .smallPermission
        let size = small ? NSSize(width: 360, height: 360) : NSSize(width: 440, height: 580)
        let options = PermissionOptions(state: PermissionState())
        try await ChatWindowFixture.withWindow(feed: try ChatWindowFixture.conversation(rounds: 16), size: size,
                                               permissions: options) { controller, window in
            let screen = try #require(NSScreen.main)
            let area = NSRect(x: screen.visibleFrame.maxX - size.width - 80, y: screen.visibleFrame.minY + 10,
                              width: size.width + 60, height: size.height + 60)
            let back = NSWindow(contentRect: area, styleMask: [.borderless], backing: .buffered, defer: false)
            back.isReleasedWhenClosed = false
            back.backgroundColor = behind == "white" ? .white : .black
            defer { back.close() }
            window.setFrameOrigin(NSPoint(x: area.minX + 30, y: area.minY + 30))
            back.orderFrontRegardless()
            window.orderFrontRegardless()
            controller.input.draft = scene == .empty ? "" : "周报先别发,等我看完第二条"
            // 列表停在中段:顶栏与输入卡片底下都压着消息
            _ = await TestWaits.untilOnMain { self.list(in: window).map { $0.contentView.bounds.minY > 100 } ?? false }
            await scrollUp(try #require(list(in: window)))
            switch scene {
            case .command, .smallCommand:
                let probe = NSTextView()
                probe.string = "/"
                probe.setSelectedRange(NSRange(location: 1, length: 0))
                controller.composerMenu.textChanged(in: probe)
            case .permission, .smallPermission:
                controller.composerMenu.openPermissionMenu?()
            case .draft, .empty:
                break
            }
            defer { controller.composerMenu.close() }
            try await Task.sleep(for: .seconds(1)) // 玻璃与过渡画好:窗口服务那一侧没有信号可等
            let tag = ProcessInfo.processInfo.environment["VELA_CHAT_SHOTS_TAG"] ?? "now"
            try await capture([back, window], area: area, on: screen,
                              to: directory.appendingPathComponent("\(tag)-\(scene.rawValue)-\(behind).png"))
        }
    }

    /// 往上滚两百来点。滚轮事件直接交给列表(不发给系统),按「用户自己滚的」算,列表不会又跟回底
    private func scrollUp(_ list: NSScrollView) async {
        let start = list.contentView.bounds.minY
        _ = await TestWaits.untilOnMain(every: .milliseconds(16)) {
            guard list.contentView.bounds.minY > start - 230 else { return true }
            if let wheel = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: 30, wheel2: 0, wheel3: 0),
               let event = NSEvent(cgEvent: wheel) {
                list.scrollWheel(with: event)
            }
            return false
        }
    }

    private func list(in window: NSWindow) -> NSScrollView? {
        ChatWindowFixture.scrollViews(in: window).max { $0.frame.height < $1.frame.height }?.view
    }

    private func capture(_ windows: [NSWindow], area: NSRect, on screen: NSScreen, to file: URL) async throws {
        let content = try await SCShareableContent.currentProcess
        let ids = Set(windows.map { CGWindowID($0.windowNumber) })
        let displayID = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
        let display = try #require(content.displays.first { $0.displayID == displayID })
        let filter = SCContentFilter(display: display, including: content.windows.filter { ids.contains($0.windowID) })
        let config = SCStreamConfiguration()
        config.sourceRect = CGRect(x: area.minX - screen.frame.minX, y: screen.frame.maxY - area.maxY,
                                   width: area.width, height: area.height)
        config.width = Int(area.width * 2)
        config.height = Int(area.height * 2)
        config.showsCursor = false
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        let png = try #require(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
        try png.write(to: file)
        #expect(content.windows.filter { ids.contains($0.windowID) }.count == windows.count)
    }
}
