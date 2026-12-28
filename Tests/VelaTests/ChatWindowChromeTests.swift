import AppKit
import SessionCore
import StatusSurface
import SwiftUI
import Testing
import TestWaits
@testable import Session
@testable import Vela

/// 对话窗口的顶栏没有分割线(2026-12-23 用户定):标题栏自己的分隔线关掉,滚动边缘的过渡渐渐没入、下沿没有一道线。
/// 那道线是系统的滚动边缘效果画的(条的下沿 0.5pt、白 7%),不归标题栏的分隔线样式管,所以两样各验各的
@MainActor
@Suite("对话窗口顶栏", .windowTurn, .timeLimit(.minutes(3)))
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
            #expect(await TestWaits.untilOnMain(within: ChatWindowApprovalProbe.patience) { scrolledDown(in: window) })
            // 过渡要过几拍才画好:等对照窗口(系统自带的过渡)里的线画出来了,这边要有也早该有了
            let control = systemEdgeWindow()
            defer { control.close() }
            #expect(await TestWaits.untilOnMain(within: ChatWindowApprovalProbe.patience, every: .milliseconds(50)) {
                scrollToMiddle(in: control)
                return !hairlines(in: control).isEmpty
            }, "系统自带的过渡不画线了:可以再看看它够不够用,够用就不必自己做(见 BarFade)")
            #expect(hairlines(in: window).isEmpty, "\(hairlines(in: window))")
        }
    }

    @Test("消息压在顶栏底下:点在顶栏上(按钮、空白处)不会穿到消息上")
    func headerTakesClicks() async throws {
        let feed = try ChatWindowFixture.conversation(rounds: 12)
        try await ChatWindowFixture.withWindow(feed: feed, size: NSSize(width: 440, height: 580)) { _, window in
            #expect(await TestWaits.untilOnMain(within: ChatWindowApprovalProbe.patience) { scrolledDown(in: window) })
            let list = try ChatWindowFixture.list(in: window)
            // 离窗口顶 `y` 点处点下去,接住的是不是消息列表
            @MainActor func reachesList(x: CGFloat, y: CGFloat) -> Bool {
                window.contentView?.superview?.hitTest(NSPoint(x: x, y: 580 - y))?.isDescendant(of: list) ?? false
            }
            #expect(!reachesList(x: 406, y: 26), "置顶按钮")
            #expect(!reachesList(x: 250, y: 26), "中间的空白")
            #expect(reachesList(x: 250, y: 300), "对照:列表中间")
        }
    }

    @Test("左上角是系统的关闭键:不压卡片的圆角、不与顶栏的字重叠;右上角只剩置顶,照样点得到")
    func systemCloseButton() async throws {
        let usage = SessionCore.TokenUsage(inputTokens: 24_000, outputTokens: 10)
        try await ChatWindowApprovalProbe.run(feed: try ChatWindowFixture.conversation(rounds: 1, usage: usage)) { probe in
            let window = probe.window
            @MainActor func gauge() -> ChatWindowApprovalProbe.Item? { probe.items.first { $0.text.hasPrefix("上下文 ") } }
            #expect(await probe.settles { gauge() != nil && probe.item("置顶对话窗口") != nil })
            let key = try #require(ChatWindowFixture.closeButton(in: window))
            #expect(ChatWindowFixture.cornerClearance(of: key, radius: DesignTokens.Radius.window) >= 8, "\(key)")
            let left = try #require(gauge()).frame
            #expect(left.minX - key.maxX >= 12, "\(key) \(left)")
            #expect(probe.items.filter { $0.text.hasPrefix("关闭") }.isEmpty, "自画的关闭键没有了")

            // 标题栏盖在顶栏上面:点置顶要落到我们自己的内容上,点关闭键落到系统的键上
            let root = try #require(window.contentView?.superview)
            @MainActor func hit(_ frame: CGRect) -> NSView? { root.hitTest(NSPoint(x: frame.midX, y: window.frame.height - frame.midY)) }
            let pin = try #require(probe.item("置顶对话窗口")).frame
            #expect(hit(pin)?.isDescendant(of: try #require(window.contentView)) == true)
            #expect(pin.maxX > window.frame.width - 30, "置顶在右上角:\(pin)")
            let close = try #require(window.standardWindowButton(.closeButton))
            #expect(hit(key) === close)
            close.performClick(nil)
            #expect(!window.isVisible)
        }
    }

    @Test("窗口最小就是 360×392:标题栏的高不多算、也不少算")
    func minimumSize() async {
        await ChatWindowFixture.withWindow(feed: ChatFeed(), size: NSSize(width: 440, height: 580)) { _, window in
            #expect(await ChatWindowFixture.squeezed(window) == NSSize(width: 360, height: 392))
            #expect(window.contentMinSize == NSSize(width: 360, height: 392))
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
        .safeAreaBar(edge: .top, spacing: 0) { Text("顶栏").frame(maxWidth: .infinity).frame(height: 48) }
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

    /// 顶栏下沿(约 48 点)上下一带里,横贯大半个宽度、厚不过 1 点的图层在哪(原点在左上角)。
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
