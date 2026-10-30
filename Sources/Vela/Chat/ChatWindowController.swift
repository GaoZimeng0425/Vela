import AppKit
import Session
import SwiftUI

/// 对话窗口(ADR-0021):普通 AppKit 窗口承载 SwiftUI 内容——全局热键在视图层之外触发,要能随时开关。
/// 窗口开着时应用临时切为普通应用(拿得到键盘);所有窗口都关了再切回菜单栏应用(`AppWindows`)。
@MainActor
final class ChatWindowController: NSObject, NSWindowDelegate {
    private let feed: ChatFeed
    private let onSend: (String) -> Void
    private var window: NSWindow?

    init(feed: ChatFeed, onSend: @escaping (String) -> Void) {
        self.feed = feed
        self.onSend = onSend
    }

    var isVisible: Bool { window?.isVisible ?? false }

    /// 热键:开着且在最前 → 收起;否则打开并聚焦输入框。
    func toggle() {
        if let window, window.isVisible, window.isKeyWindow {
            window.close()
        } else {
            show()
        }
    }

    func show() {
        let window = window ?? makeWindow()
        self.window = window
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    private func makeWindow() -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 440, height: 580),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false)
        window.title = "Vela 对话"
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: ChatView(feed: feed, onSend: onSend))
        window.delegate = self
        if !window.setFrameUsingName(Self.autosaveName) { window.center() }
        window.setFrameAutosaveName(Self.autosaveName)
        return window
    }

    private static let autosaveName = "VelaChatWindow"

    func windowWillClose(_ notification: Notification) {
        AppWindows.restoreAccessoryIfNoWindows()
    }
}

/// 设置窗口与对话窗口共用的激活策略:有普通窗口开着就保持普通应用,全关了才回菜单栏应用。
@MainActor
enum AppWindows {
    static func restoreAccessoryIfNoWindows() {
        // 关闭回调时窗口可能还算可见:下一轮再看
        DispatchQueue.main.async {
            let open = NSApp.windows.contains { $0.isVisible && $0.canBecomeMain && !($0 is NSPanel) }
            if !open { NSApp.setActivationPolicy(.accessory) }
        }
    }
}
