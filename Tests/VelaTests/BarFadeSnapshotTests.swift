import AppKit
import SwiftUI
import Testing
import TestWaits
@testable import Vela

/// 条底下的过渡上屏留影(见 WindowSnapshot;给了 VELA_CHAT_SHOTS 才跑):对话窗口的顶栏与设置窗口的标题栏是同一种
@MainActor
@Suite("条底下的过渡上屏留影", .enabled(if: WindowSnapshot.directory != nil), .serialized, .timeLimit(.minutes(2)))
struct BarFadeSnapshotTests {
    /// 滚到中段(标题后面压着字)、停在最上面、一条很长的回复(每行一样的字,量过渡里各行的对比度用)
    enum ChatScene: String, CaseIterable { case middle, top, lines }

    @Test("对话窗口留影", arguments: ["white", "black"], ChatScene.allCases)
    func shootChat(behind: String, scene: ChatScene) async throws {
        let feed = scene == .lines
            ? try ChatWindowFixture.conversation(rounds: 1, answer: Array(repeating: "同样的一行字,量它剩几成", count: 60).joined(separator: "  \n"))
            : try ChatWindowFixture.conversation(rounds: 16)
        try await ChatWindowFixture.withWindow(feed: feed, size: NSSize(width: 440, height: 580)) { _, window in
            try await WindowSnapshot.shoot(window, behind: behind, as: "chat-\(scene.rawValue)") {
                let list = try #require(ChatWindowFixture.scrollViews(in: window).max { $0.frame.height < $1.frame.height }?.view)
                // 等它先停到底,往上滚同样的一段才落在同一处:标题后面正好压着字
                #expect(await TestWaits.untilOnMain {
                    let seen = list.contentView.bounds
                    return seen.minY > 100 && seen.maxY >= (list.documentView?.frame.height ?? 0) + list.contentInsets.bottom - 1
                })
                await WindowSnapshot.wheel(list, upTo: scene == .top ? -list.contentInsets.top : list.contentView.bounds.minY - 210)
            }
        }
    }

    /// 截「界面预览」那一页:内容最长,不读用户的配置
    @Test("设置窗口留影", arguments: ["white", "black"], [false, true])
    func shootSettings(behind: String, scrolled: Bool) async throws {
        _ = NSApplication.shared
        let policy = NSApp.activationPolicy()
        defer { NSApp.setActivationPolicy(policy) } // 设置窗口一出来就把应用切成普通应用
        // 只登记默认值,不落盘,也就不用删:截完再删的话,还活着的设置页会跟着跳到热键页,那一页要读应用的环境
        UserDefaults.standard.register(defaults: [SettingsWindow.pageKey: SettingsPage.preview.rawValue])
        let host = NSHostingController(rootView: SettingsView())
        host.sceneBridgingOptions = .toolbars
        let window = NSWindow(contentViewController: host)
        window.isReleasedWhenClosed = false
        window.styleMask = [.titled, .closable, .resizable, .fullSizeContentView]
        // 真的窗口场景里系统自己做的三样,手工建的窗口不做或时有时无:标题;带工具栏;藏掉工具栏的底,标题栏就是透明的
        window.title = SettingsPage.preview.title
        window.toolbar = NSToolbar()
        window.titlebarAppearsTransparent = true
        window.setContentSize(NSSize(width: 720, height: 520))
        defer { window.close() }
        try await WindowSnapshot.shoot(window, behind: behind, as: scrolled ? "settings" : "settings-top") {
            #expect(await TestWaits.untilOnMain { (page(in: window)?.documentView?.frame.height ?? 0) > 1000 })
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
