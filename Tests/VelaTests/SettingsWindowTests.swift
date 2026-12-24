import AppKit
import SwiftUI
import Testing
import TestWaits
@testable import Vela

/// 设置窗口左上角的键(苹果规范 settings.md › macOS:最小化与缩放变灰)。最小化与全屏由 SwiftUI 的窗口修饰管,
/// 它们只在真的窗口场景里生效,单元测试装不起来,这里只验缩放键
@MainActor
@Suite("设置窗口的键 SettingsWindow", .windowTurn, .timeLimit(.minutes(3)))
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

    /// 右边装最宽的那一页「界面预览」:内容区比它要的窄,多出来的就从左右两边裁掉,字贴住边栏的分隔线
    @Test("窗口缩到最小:边栏里每一页的名字都是全的,与拉宽后画出来一样长;「界面预览」页左右各空 24,一点没被裁")
    func fitsEverythingAtItsNarrowest() async throws {
        let window = makeWindow()
        defer { window.close() }
        window.appearance = NSAppearance(named: .aqua) // 离屏画出来是深色的字、透明的底
        let host = NSHostingController(rootView: SettingsColumns(page: .constant(.preview)) { _ in PreviewSettingsPage() })
        host.sceneBridgingOptions = .toolbars
        window.contentViewController = host
        window.setContentSize(NSSize(width: 100, height: 460))
        window.orderBack(nil)
        #expect(await TestWaits.untilOnMain(within: ChatWindowApprovalProbe.patience) {
            window.contentView?.layoutSubtreeIfNeeded()
            return sidebar(in: window)?.numberOfRows == SettingsPage.allCases.count
        })
        let (split, list) = (try #require(splitView(in: window.contentView)), try #require(sidebar(in: window)))
        let narrow = split.arrangedSubviews[0].frame.width
        await ChatWindowApprovalProbe.reading {
            @MainActor func samples() -> [CGRect] { ChatWindowApprovalProbe.items(in: window).filter { $0.text.hasSuffix("的样例") }.map(\.frame) }
            #expect(await TestWaits.untilOnMain(within: ChatWindowApprovalProbe.patience) {
                window.contentView?.layoutSubtreeIfNeeded()
                return samples().count == PreviewSettingsTests.sections.count
            })
            let cut = samples().filter { abs($0.minX - narrow - 24) > 1 || abs(window.frame.width - $0.maxX - 24) > 1 }
            #expect(cut.isEmpty, "窗口 \(window.frame.width),边栏 \(narrow),样例的底板 \(cut)")
        }
        let shown = try titleWidths(in: list)
        // 对照:窗口与边栏都拉宽,名字一定放得下
        window.setContentSize(NSSize(width: 1000, height: 460))
        split.setPosition(240, ofDividerAt: 0)
        #expect(await TestWaits.untilOnMain(within: ChatWindowApprovalProbe.patience) {
            window.contentView?.layoutSubtreeIfNeeded()
            return split.arrangedSubviews[0].frame.width > narrow + 15
        })
        let whole = try titleWidths(in: list)
        #expect(whole.allSatisfy { $0 > 30 }, "\(whole)")
        #expect(shown == whole)
    }

    @Test("留影装的那扇设置窗口:画出来之后应用没被切到前台,也没变成普通应用")
    func snapshotWindowDoesNotActivate() async throws {
        let policy = NSApplication.shared.activationPolicy()
        let window = BarFadeSnapshotTests.settingsWindow()
        defer { window.close() }
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.orderBack(nil)
        #expect(await TestWaits.untilOnMain(within: ChatWindowApprovalProbe.patience) {
            window.contentView?.layoutSubtreeIfNeeded()
            return (BarFadeSnapshotTests.page(in: window)?.documentView?.frame.height ?? 0) > 1000
        })
        #expect(NSApp.activationPolicy() == policy)
        #expect(!NSApp.isActive)
    }

    private func sidebar(in window: NSWindow) -> NSTableView? {
        ChatWindowFixture.scrollViews(in: window).lazy.compactMap { $0.view.documentView as? NSTableView }.first
    }

    private func splitView(in view: NSView?) -> NSSplitView? {
        guard let view else { return nil }
        return view as? NSSplitView ?? view.subviews.lazy.compactMap { splitView(in: $0) }.first
    }

    /// 边栏每一行画出来的图标加名字一直到哪一列(点)。名字放不下时末尾换成省略号,到的列就不一样
    private func titleWidths(in list: NSTableView) throws -> [Int] {
        try (0..<list.numberOfRows).map { row in
            let cell = try #require(list.view(atColumn: 0, row: row, makeIfNecessary: true))
            cell.layoutSubtreeIfNeeded()
            let picture = try #require(cell.bitmapImageRepForCachingDisplay(in: cell.bounds))
            cell.cacheDisplay(in: cell.bounds, to: picture)
            let scale = picture.pixelsWide / Int(cell.bounds.width)
            let last = (0..<picture.pixelsWide).last { x in
                (0..<picture.pixelsHigh).contains { (picture.colorAt(x: x, y: $0)?.alphaComponent ?? 0) > 0.2 }
            }
            return try #require(last, "第 \(row) 行什么都没画出来") / scale
        }
    }
}
