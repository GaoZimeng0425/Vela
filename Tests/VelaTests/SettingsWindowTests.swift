import AppKit
import Testing
@testable import Vela

/// 设置窗口左上角的键(苹果规范 settings.md › macOS:最小化与缩放变灰)。最小化与全屏由 SwiftUI 的窗口修饰管,
/// 它们只在真的窗口场景里生效,单元测试装不起来,这里只验缩放键
@MainActor
@Suite("设置窗口的键 SettingsWindow", .timeLimit(.minutes(1)))
struct SettingsWindowTests {
    private func makeWindow() -> NSWindow {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 460),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        return window
    }

    @Test("打开之后缩放键是灰的,关闭键照常;拖边仍能改大小;改了大小、换了标题还是灰的")
    func zoomIsDimmedButResizable() throws {
        let window = makeWindow()
        window.identifier = NSUserInterfaceItemIdentifier(SettingsWindow.id)
        defer { window.close() }
        SettingsWindow.raise()
        window.setContentSize(NSSize(width: 700, height: 500))
        window.title = "权限"
        window.layoutIfNeeded()
        #expect(try #require(window.standardWindowButton(.zoomButton)).isEnabled == false)
        #expect(try #require(window.standardWindowButton(.closeButton)).isEnabled)
        #expect(window.styleMask.contains(.resizable))
    }
}
