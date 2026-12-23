import AppKit
import SwiftUI
import Testing
import TestWaits
@testable import Vela

/// 设置窗口上屏留影(见 WindowSnapshot;给了 VELA_CHAT_SHOTS 才跑):标题栏底下与对话窗口的顶栏是同一种过渡。
/// 截「界面预览」那一页:内容最长,不读用户的配置
@MainActor
@Suite("设置窗口上屏留影", .enabled(if: WindowSnapshot.directory != nil), .serialized, .timeLimit(.minutes(1)))
struct SettingsWindowSnapshotTests {
    @Test("留影", arguments: ["white", "black"], [false, true])
    func shoot(behind: String, scrolled: Bool) async throws {
        _ = NSApplication.shared
        let policy = NSApp.activationPolicy()
        defer { NSApp.setActivationPolicy(policy) } // 设置窗口一出来就把应用切成普通应用
        // 只登记默认值,不落盘,也就不用删:截完再删的话,还活着的设置页会跟着跳到热键页,那一页要读应用的环境
        UserDefaults.standard.register(defaults: [SettingsWindow.pageKey: SettingsPage.preview.rawValue])
        let host = NSHostingController(rootView: SettingsView())
        host.sceneBridgingOptions = .all // 标题与工具栏照窗口场景那样接到窗口上
        let window = NSWindow(contentViewController: host)
        window.isReleasedWhenClosed = false
        window.styleMask = [.titled, .closable, .resizable, .fullSizeContentView]
        // 真的窗口场景里系统自己做的两样(手工建的窗口不做):带工具栏;藏掉工具栏的底,标题栏就是透明的
        window.toolbar = NSToolbar()
        window.titlebarAppearsTransparent = true
        window.setContentSize(NSSize(width: 720, height: 520))
        defer { window.close() }
        try await WindowSnapshot.shoot(window, behind: behind, as: scrolled ? "settings" : "settings-top") {
            #expect(await TestWaits.untilOnMain { page(in: window) != nil && window.title == SettingsPage.preview.title })
            // 「思考中」那一段的说明正好压在标题后面
            guard scrolled, let page = page(in: window) else { return }
            page.contentView.scroll(to: NSPoint(x: 0, y: 380))
            page.reflectScrolledClipView(page.contentView)
        }
    }

    /// 右边那一页的滚动视图(左边还有侧栏的)
    private func page(in window: NSWindow) -> NSScrollView? {
        ChatWindowFixture.scrollViews(in: window).max { $0.frame.width < $1.frame.width }?.view
    }
}
