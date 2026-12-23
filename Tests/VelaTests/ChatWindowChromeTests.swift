import AppKit
import SwiftUI
import Testing
import TestWaits
@testable import Session
@testable import Vela

/// 对话窗口的顶栏没有分割线(2026-12-23 用户定):标题栏自己的分隔线关掉,滚动边缘的过渡渐渐没入、下沿没有一道线。
/// 那道线是系统的滚动边缘效果画的(条的下沿 0.5pt、白 7%),不归标题栏的分隔线样式管,所以两样各验各的
@MainActor
@Suite("对话窗口顶栏", .timeLimit(.minutes(1)))
struct ChatWindowChromeTests {
    @Test("标题栏的分隔线样式是「无」")
    func titlebarHasNoSeparator() async {
        await ChatWindowFixture.withWindow(feed: ChatFeed(), size: NSSize(width: 440, height: 580)) { _, window in
            #expect(window.titlebarSeparatorStyle == .none)
        }
    }

    @Test("消息滚到顶栏底下:顶栏下沿没有一道贯通的细线")
    func headerEdgeHasNoLine() async throws {
        let feed = try ChatWindowFixture.conversation(rounds: 12)
        await ChatWindowFixture.withWindow(feed: feed, size: NSSize(width: 440, height: 580)) { _, window in
            #expect(await TestWaits.untilOnMain { scrolledDown(in: window) })
            // 过渡要过几拍才画好:等对照窗口(系统自带的过渡)里的线画出来了,这边要有也早该有了
            let control = systemEdgeWindow()
            defer { control.close() }
            #expect(await TestWaits.untilOnMain(every: .milliseconds(50)) { scrollToMiddle(in: control); return !hairlines(in: control).isEmpty },
                    "系统自带的过渡不画线了:FadingBarGlass 那套绕法可以拆了")
            #expect(hairlines(in: window).isEmpty, "\(hairlines(in: window))")
        }
    }

    /// 对照:同样配置的窗口,顶栏只用系统自带的 `safeAreaBar` 加柔和过渡
    private func systemEdgeWindow() -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 440, height: 580),
                              styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        window.contentView = NSHostingView(rootView: ScrollView {
            Color.clear.frame(maxWidth: .infinity).frame(height: 3000)
        }
        .safeAreaBar(edge: .top, spacing: 0) { Text("顶栏").frame(maxWidth: .infinity).frame(height: 66) }
        .scrollEdgeEffectStyle(.soft, for: .top)
        .ignoresSafeArea())
        window.contentView?.layoutSubtreeIfNeeded()
        return window
    }

    private func scrollToMiddle(in window: NSWindow) {
        guard let list = ChatWindowFixture.scrollViews(in: window).first?.view, list.contentView.bounds.minY < 100 else { return }
        list.contentView.scroll(to: NSPoint(x: 0, y: 1000))
        list.reflectScrolledClipView(list.contentView)
    }

    /// 消息列表离开了开头:顶栏底下压着消息,过渡才会出来
    private func scrolledDown(in window: NSWindow) -> Bool {
        let list = ChatWindowFixture.scrollViews(in: window).max { $0.frame.height < $1.frame.height }
        return (list?.view.contentView.bounds.minY ?? 0) > 100
    }

    /// 顶栏下沿(约 66 点)上下一带里,横贯大半个宽度、厚不过 1 点的图层在哪(原点在左上角)。
    /// 只看这一带:窗口卡片的顶边自己有一道 1 点的高光。离屏画不出玻璃,没法比像素,所以直接找画线的图层
    private func hairlines(in window: NSWindow) -> [CGRect] {
        guard let root = window.contentView?.layer else { return [] }
        var found: [CGRect] = []
        func walk(_ layer: CALayer) {
            guard !layer.isHidden, layer.opacity > 0 else { return }
            let frame = layer.convert(layer.bounds, to: root)
            if frame.height > 0, frame.height <= 1, frame.width > root.bounds.width / 2, (40...100).contains(frame.minY) { found.append(frame) }
            layer.sublayers?.forEach(walk)
        }
        walk(root)
        return found
    }
}
