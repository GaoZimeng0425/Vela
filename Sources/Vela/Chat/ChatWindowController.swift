import AppKit
import Session
import SwiftUI

/// 对话窗口(ADR-0021):普通 AppKit 窗口承载 SwiftUI 内容——全局热键在视图层之外触发,要能随时开关。
/// 窗口开着时应用临时切为普通应用(拿得到键盘);所有窗口都关了再切回菜单栏应用(`AppWindows`)。
@MainActor
final class ChatWindowController: NSObject, NSWindowDelegate {
    private let feed: ChatFeed
    private let onSend: (String) -> Void
    private let voice: ChatVoiceInput
    private var window: NSWindow?
    /// 草稿(发送失败时还回输入框)
    let input = ChatInputModel()

    init(feed: ChatFeed, voice: ChatVoiceInput, onSend: @escaping (String) -> Void) {
        self.feed = feed
        self.voice = voice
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
        // 系统可能不批准激活(协作式激活):窗口本身也提到最上层,用户一点就拿到键盘(同设置窗口)
        window.orderFrontRegardless()
        // 透明窗口的阴影按已画出的像素算:等 SwiftUI 画完卡片再重算,否则首开可能是方的或没有
        DispatchQueue.main.async { window.invalidateShadow() }
        input.focusToken += 1
    }

    /// 语音输入识别出的文字:接在草稿末尾,输入框拿回焦点(不自动发送,用户确认后再发)。
    func insertDictation(_ text: String) {
        input.draft = Self.appending(text, to: input.draft)
        input.focusToken += 1
    }

    /// 接在草稿末尾;前后都是拉丁字母或数字时补一个空格(中文直接相接)。
    static func appending(_ text: String, to draft: String) -> String {
        guard let last = draft.last, let first = text.first else { return draft + text }
        let needsSpace = !last.isWhitespace && last.isASCII && (last.isLetter || last.isNumber || last.isPunctuation)
            && first.isASCII && (first.isLetter || first.isNumber)
        return draft + (needsSpace ? " " : "") + text
    }

    /// 没发出去的文字还回输入框(输入框已有新内容就接在后面)。
    func restoreDraft(_ text: String) {
        input.draft = input.draft.isEmpty ? text : text + "\n" + input.draft
    }

    private func makeWindow() -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 440, height: 580),
            // 不可最小化:最小化后不算「开着」,可能被切回菜单栏应用后找不回
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false)
        window.title = "Vela 对话"  // 标题栏隐藏,标题仍供窗口菜单与辅助功能使用
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            window.standardWindowButton(button)?.isHidden = true  // 关闭按钮由卡片右上角提供
        }
        window.standardWindowButton(.zoomButton)?.isEnabled = false  // 隐藏的标题栏区域双击不再铺满屏幕
        // 透明窗口:圆角卡片与底色由 SwiftUI 画,阴影跟着卡片轮廓
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.isMovableByWindowBackground = true
        window.appearance = NSAppearance(named: .darkAqua)
        window.isReleasedWhenClosed = false
        let content = ChatView(feed: feed, input: input, voice: voice, onSend: onSend) { [weak window] in window?.performClose(nil) }
        window.contentView = NSHostingView(rootView: content)
        window.delegate = self
        if !window.setFrameUsingName(Self.autosaveName) { window.center() }
        window.setFrameAutosaveName(Self.autosaveName)
        return window
    }

    private static let autosaveName = "VelaChatWindow"

    func windowWillClose(_ notification: Notification) {
        voice.discard()  // 录音中关窗 = 作废,别让麦克风在看不见的地方开着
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
