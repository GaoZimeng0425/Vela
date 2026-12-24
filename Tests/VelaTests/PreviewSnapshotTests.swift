import AppKit
import Testing
import TestWaits
@testable import Vela

/// 「界面预览」整页分段上屏留影(见 WindowSnapshot;给了 VELA_CHAT_SHOTS 才跑):深色、浅色的窗口各一套,
/// 再加一张:浅色的窗口里在页首选了「深色」
@MainActor
@Suite("界面预览上屏留影", .enabled(if: WindowSnapshot.directory != nil), .serialized, .timeLimit(.minutes(3)))
struct PreviewSnapshotTests {
    enum Look: String, CaseIterable { case dark, light, picked }

    @Test("整页分段", arguments: Look.allCases)
    func shootPage(look: Look) async throws {
        let policy = NSApplication.shared.activationPolicy()
        defer { NSApp.setActivationPolicy(policy) } // 设置窗口一出来就把应用切成普通应用
        let window = BarFadeSnapshotTests.settingsWindow()
        defer { window.close() }
        let height = min(860, (NSScreen.main?.visibleFrame.height ?? 900) - 80)
        window.setContentSize(NSSize(width: 860, height: height))
        var (part, offset, end) = (0, CGFloat(0), CGFloat(1))
        while offset < end, part < (look == .picked ? 1 : 12) { // 一页六七千点高,十二段够了
            part += 1
            try await WindowSnapshot.shoot(window, behind: look == .dark ? "black" : "white", as: "page-\(look.rawValue)-\(part)", dark: look == .dark) {
                #expect(await TestWaits.untilOnMain { (BarFadeSnapshotTests.page(in: window)?.documentView?.frame.height ?? 0) > 1000 })
                let page = try #require(BarFadeSnapshotTests.page(in: window))
                if look == .picked, part == 1 { try pickDark(in: window) }
                let bar = page.contentInsets.top
                page.contentView.scroll(to: NSPoint(x: 0, y: offset - bar))
                page.reflectScrolledClipView(page.contentView)
                end = page.documentView?.frame.height ?? 0
                offset += page.frame.height - bar - 40 // 上下两段叠一点,接缝处看得全
            }
        }
        if look != .picked { #expect(offset >= end) }
    }

    private func pickDark(in window: NSWindow) throws {
        func find(_ view: NSView?) -> NSSegmentedControl? {
            guard let view else { return nil }
            return view as? NSSegmentedControl ?? view.subviews.lazy.compactMap { find($0) }.first
        }
        let picker = try #require(find(window.contentView))
        picker.selectedSegment = 2
        picker.sendAction(picker.action, to: picker.target)
    }
}
