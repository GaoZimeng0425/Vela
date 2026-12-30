import AppKit
import StatusSurface
import SwiftUI
import Testing
import TestWaits
@testable import Vela

/// 动画的几样零件单独看:气泡进场与「回到最新」的样子画出来是什么、过渡接没接上、节拍
@MainActor
@Suite("对话窗口动画零件", .serialized, .windowTurn, .motionSwitch, .timeLimit(.minutes(5)))
struct ChatMotionPartsTests {
    @Test("气泡进场途中:比终态淡、小、低")
    func entranceEffectDraws() throws {
        let entrance = SentEntrance()
        let final = try ink(Color.black.modifier(SentEntranceEffect(entrance: entrance, messageID: 1)))
        entrance.begin(1)
        entrance.advance(to: 0.5)
        let midway = try ink(Color.black.modifier(SentEntranceEffect(entrance: entrance, messageID: 1)))
        let other = try ink(Color.black.modifier(SentEntranceEffect(entrance: entrance, messageID: 2)))
        #expect(midway.alpha < final.alpha * 0.7 && midway.bounds.width < final.bounds.width - 1, "\(midway) \(final)")
        #expect(midway.bounds.maxY > final.bounds.maxY + 2, "\(midway) \(final)")
        #expect(other == final, "别的行不动")
    }

    @Test("「回到最新」没出现时的样子:全透明、缩到 0.8、往下一个 md")
    func latestButtonPoses() throws {
        #expect(LatestButtonPose.hidden == LatestButtonPose(opacity: 0, scale: 0.8, drop: DesignTokens.Spacing.md))
        #expect(LatestButtonPose.shown == LatestButtonPose(opacity: 1, scale: 1, drop: 0))
        let shown = try ink(Color.black.modifier(LatestButtonPoseEffect(pose: .shown)))
        // 全透明画不出墨,另换一个半透明的量缩放与位移
        let half = LatestButtonPose(opacity: 0.5, scale: LatestButtonPose.hidden.scale, drop: LatestButtonPose.hidden.drop)
        let moved = try ink(Color.black.modifier(LatestButtonPoseEffect(pose: half)))
        #expect(moved.alpha < shown.alpha * 0.7 && moved.bounds.width < shown.bounds.width - 10)
        #expect(moved.bounds.maxY > shown.bounds.maxY + 8, "锚在底边:下沿整个往下挪 \(moved) \(shown)")
    }

    @Test("过渡接在那一粒上:出现从没出现的样子起,收走回到它;减少动态效果时一直是停稳的样子", arguments: [false, true])
    func latestButtonUsesTheTransition(reduced: Bool) async throws {
        try await ChatMotion.run(reduced: reduced) {
            let offer = LatestOffer()
            var poses: [LatestButtonPose] = []
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 300), styleMask: [.titled],
                                  backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.contentView = NSHostingView(rootView: LatestHost(offer: offer) { poses.append($0) })
            @MainActor func render() async throws {
                window.contentView?.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(100))
            }
            try await render()
            offer.update(true)
            try await render()
            #expect(poses.contains(.shown) && poses.contains(.hidden) == !reduced, "\(poses)")
            poses = []
            offer.update(false)
            try await render()
            #expect(poses.contains(.hidden) == !reduced, "\(poses)")
        }
    }

    @Test("节拍:屏幕刷新不回调时换成定时器照样打;停了就不再打")
    func clockTicksAndStops() async throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let view = try #require(window.contentView) // 窗口不上屏:刷新的回调不来
        let clock = DisplayLinkClock()
        var times: [TimeInterval] = []
        clock.start(on: view) { times.append($0) }
        #expect(await TestWaits.untilOnMain { times.count >= 5 })
        clock.stop()
        let count = times.count
        try await Task.sleep(for: .milliseconds(200))
        #expect(times.count == count)
        #expect(zip(times, times.dropFirst()).allSatisfy { $0 < $1 }, "\(times)")
    }

    @Test("节拍:链接静默时定时器顶着;链接一回调就交还给它,不撤")
    func clockReturnsToTheLink() async throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let clock = DisplayLinkClock(silence: .seconds(1))
        var times: [TimeInterval] = []
        clock.start(on: try #require(window.contentView)) { times.append($0) }
        defer { clock.stop() }
        #expect(await TestWaits.untilOnMain { times.count >= 3 }, "静默了:定时器打拍")
        clock.linkRefreshed(at: 1)
        let count = times.count
        try await Task.sleep(for: .milliseconds(100))
        #expect(times.count == count, "链接回来了,定时器让开")
        #expect(await TestWaits.untilOnMain { times.count > count }, "又静默了,定时器接着顶")
    }

    @Test("贴顶的那一轮是不是最后一块:号对上算;临时行号没了(刚换成真的那一行)也算;别的不算")
    func sentTurnStaysLast() {
        #expect(ChatView.isLast(sent: 5, among: [1, 5]))
        #expect(ChatView.isLast(sent: -1, among: [1, 9]))
        #expect(!ChatView.isLast(sent: -1, among: [-1, 9]))
        #expect(!ChatView.isLast(sent: 5, among: [5, 9]))
        #expect(!ChatView.isLast(sent: 5, among: [1, 9]))
        #expect(!ChatView.isLast(sent: nil, among: [1]) && !ChatView.isLast(sent: -1, among: []))
    }

    // MARK: - 道具

    private struct LatestHost: View {
        let offer: LatestOffer
        let observe: @MainActor (LatestButtonPose) -> Void

        var body: some View {
            Color.clear
                .frame(width: 200, height: 40)
                .anchorPreference(key: CardKey.self, value: .bounds) { $0 }
                .frame(width: 300, height: 300, alignment: .bottom)
                .overlayPreferenceValue(CardKey.self) { card in
                    LatestButtonLayer(offer: offer, card: card, coverOverhang: 0, listHeight: 200, action: {}, returnFocus: {},
                                      observePose: observe)
                }
        }
    }

    private struct CardKey: PreferenceKey {
        static var defaultValue: Anchor<CGRect>? { nil }
        static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) { value = value ?? nextValue() }
    }

    /// 画出来的墨:占哪一块、最实处多实
    private struct Ink: Equatable {
        var bounds: CGRect
        var alpha: Double
    }

    private func ink(_ view: some View) throws -> Ink {
        let renderer = ImageRenderer(content: view.frame(width: 100, height: 40).padding(40))
        let image = try #require(renderer.cgImage)
        let bitmap = NSBitmapImageRep(cgImage: image)
        var bounds = CGRect.null
        var alpha = 0.0
        for y in 0..<bitmap.pixelsHigh {
            for x in 0..<bitmap.pixelsWide {
                let value = bitmap.colorAt(x: x, y: y)?.alphaComponent ?? 0
                guard value > 0.01 else { continue }
                alpha = max(alpha, value)
                bounds = bounds.union(CGRect(x: x, y: y, width: 1, height: 1))
            }
        }
        return Ink(bounds: bounds, alpha: alpha)
    }
}
