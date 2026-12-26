import AppKit
import Observation
import StatusSurface
import SwiftUI

// 用户自己引起的一次性滚动(发出一句、点「回到最新」)怎么走(docs/design/chat-window.md「动效」)。
//
// 为什么自己一拍拍摆滚动视图,不用系统的动画:2026-12-26 探针(macOS 27、按需排版的列表)试了 `withAnimation` 里的
// `ScrollViewProxy.scrollTo`、`ScrollPosition.scrollTo` 和 `NSClipView.animator`,屏幕睡着时三种都停在原位不走
// (靠屏幕刷新推进,测试量不到,亮屏下的样子没量过)。自己摆:每拍重读「最末在哪」,走到一半目标变了接着走;
// 气泡进场用同一个进度,天然同一条曲线、同时走完

/// 一段路的账,纯逻辑:这一拍偏移该摆到哪儿,或者发现偏移被别人挪了
struct GlidePath {
    enum Step: Equatable {
        /// 摆到这个偏移
        case move(CGFloat)
        /// 用户往上挪了:停下,交还给他
        case userTookOver(from: CGFloat)
    }

    /// 往回差这么多以内是按像素对齐带出来的,不算用户
    static let tolerance: CGFloat = 1

    /// 走到哪一成了(曲线之后,0–1)
    private(set) var progress: CGFloat = 0
    /// 上一拍摆完时:偏移、内容高、可视范围高
    private var last: (offset: CGFloat, content: CGFloat, viewport: CGFloat)?

    /// `offset` 是此刻的偏移,`target` 是此刻的最末。内容高或可视范围变了的那一拍,偏移往回是系统在改估值,不算用户
    mutating func step(offset: CGFloat, target: CGFloat, content: CGFloat, viewport: CGFloat, progress next: CGFloat) -> Step {
        if let last, offset < last.offset - Self.tolerance, content == last.content, viewport == last.viewport {
            return .userTookOver(from: last.offset)
        }
        // 离得太远:先直接到离最末一屏内,只走最后这一段
        let base = max(offset, target - viewport)
        let share = progress < 1 ? (next - progress) / (1 - progress) : 1
        progress = next
        return .move(next >= 1 ? target : base + (target - base) * share)
    }

    /// 实际摆到了哪儿(滚动视图会按像素取整)
    mutating func moved(to offset: CGFloat, content: CGFloat, viewport: CGFloat) {
        last = (offset, content, viewport)
    }
}

/// 刚发出的那句话的进场进度:只有那一行读 `progress`,每拍只重画它
@MainActor
@Observable
final class SentEntrance {
    private(set) var messageID: Int?
    private(set) var progress: CGFloat = 1

    func begin(_ id: Int) {
        progress = 0
        messageID = id
    }

    func advance(to value: CGFloat) {
        if messageID != nil { progress = value }
    }

    func finish() {
        if messageID != nil { messageID = nil }
        progress = 1
    }
}

/// 气泡进场:从输入卡片那一侧上来——淡入、从略小放大(锚在右下)、上移
struct SentEntranceEffect: ViewModifier {
    /// 进场开始时的大小
    static let startScale: CGFloat = 0.92

    let entrance: SentEntrance
    let messageID: Int

    func body(content: Content) -> some View {
        let progress = entrance.messageID == messageID ? entrance.progress : 1
        content
            .opacity(progress)
            .scaleEffect(Self.startScale + (1 - Self.startScale) * progress, anchor: .bottomTrailing)
            .offset(y: (1 - progress) * DesignTokens.Spacing.md)
    }
}

/// 按 `motion.travel` 一拍拍摆消息列表的滚动视图
@MainActor
final class ScrollGlide {
    /// 怎么收的场
    enum Ending {
        /// 走完了,或者不该再走了
        case arrived
        /// 用户接手:他从 `from` 挪到了 `to`
        case userTookOver(from: CGFloat, to: CGFloat, distanceToEnd: CGFloat)
    }

    /// 多久摆一拍。不用屏幕刷新的回调:屏幕睡着时它不走,列表会停在半路
    private static let beat: Duration = .milliseconds(8)
    /// 主线程卡了一下时一拍最多补这么多时间:宁可走得久一点,也不瞬移
    private static let longestStep: TimeInterval = 1.0 / 30

    let entrance = SentEntrance()
    /// 列表内容里的一个占位视图,靠它找到滚动视图
    weak var anchor: NSView?
    private var task: Task<Void, Never>?
    private var liveScroll: NSObjectProtocol?
    private var wheel: Any?

    /// 能走动画:窗口在屏上、系统没开「减少动态效果」
    private var scrollView: NSScrollView? {
        guard !ReducedMotion.isOn(), let scroll = anchor?.enclosingScrollView, scroll.window?.isVisible == true else { return nil }
        return scroll
    }

    /// 开始走。走不了(见 scrollView)交回假,调用方照旧瞬时到位。`shouldContinue` 每拍问一次
    func start(entering id: Int?, shouldContinue: @escaping @MainActor () -> Bool,
               end: @escaping @MainActor (Ending) -> Void) -> Bool {
        cancel()
        guard let scroll = scrollView else { return false }
        if let id { entrance.begin(id) }
        hold(scroll)
        let finish: @MainActor (Ending) -> Void = { [weak self] ending in
            self?.cancel()
            end(ending)
        }
        watchHand(on: scroll) { [weak scroll] in
            guard let scroll else { return }
            let offset = scroll.contentView.bounds.minY
            finish(.userTookOver(from: offset, to: offset, distanceToEnd: Self.end(of: scroll) - offset))
        }
        task = Task { @MainActor [weak self, weak scroll] in
            var path = GlidePath()
            var elapsed: TimeInterval = 0
            var previous = ContinuousClock.now
            while elapsed < DesignTokens.Motion.travelDuration {
                try? await Task.sleep(for: Self.beat, tolerance: .zero)
                guard !Task.isCancelled else { return }
                guard let self, let scroll, shouldContinue() else { return finish(.arrived) }
                let now = ContinuousClock.now
                elapsed += min((now - previous) / .seconds(1), Self.longestStep)
                previous = now
                let progress = DesignTokens.Motion.travelCurve.value(at: min(1, elapsed / DesignTokens.Motion.travelDuration))
                if let ending = self.advance(scroll, along: &path, to: progress) { return finish(ending) }
            }
            finish(.arrived)
        }
        return true
    }

    /// 认出用户的手:手指搭上来(触控板手势、拖滚动条),或在列表上往上拨了滚轮。偏移自己往回也认(GlidePath),
    /// 但用户翻的那一下常带着按需排版的估值一起变,单靠偏移认不准
    private func watchHand(on scroll: NSScrollView, _ took: @escaping @MainActor () -> Void) {
        liveScroll = NotificationCenter.default.addObserver(forName: NSScrollView.willStartLiveScrollNotification,
                                                            object: scroll, queue: nil) { _ in
            MainActor.assumeIsolated { took() }
        }
        wheel = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak scroll] event in
            MainActor.assumeIsolated {
                if let scroll, event.window === scroll.window, event.scrollingDeltaY > 0,
                   scroll.bounds.contains(scroll.convert(event.locationInWindow, from: nil)) {
                    took()
                }
            }
            return event
        }
    }

    /// 系统记着上一次 `scrollTo` 到的是最末,内容一长它自己就把列表带过去,一帧就到了、没路可走;
    /// 自己摆一下偏移(挪半个点再挪回来),它才放手
    private func hold(_ scroll: NSScrollView) {
        let clip = scroll.contentView
        let origin = clip.bounds.origin
        for point in [NSPoint(x: origin.x, y: origin.y - 0.5), origin] {
            clip.scroll(to: point)
            scroll.reflectScrolledClipView(clip)
        }
    }

    /// 停下:气泡直接到位
    func cancel() {
        task?.cancel()
        task = nil
        liveScroll.map(NotificationCenter.default.removeObserver)
        liveScroll = nil
        wheel.map(NSEvent.removeMonitor)
        wheel = nil
        entrance.finish()
    }

    /// 走一拍;用户接手了交回收场
    private func advance(_ scroll: NSScrollView, along path: inout GlidePath, to progress: CGFloat) -> Ending? {
        scroll.layoutSubtreeIfNeeded()
        let clip = scroll.contentView
        let content = scroll.documentView?.frame.height ?? 0
        let offset = clip.bounds.minY, target = Self.end(of: scroll)
        let viewport = clip.bounds.height - scroll.contentInsets.top - scroll.contentInsets.bottom
        switch path.step(offset: offset, target: target, content: content, viewport: viewport, progress: progress) {
        case .userTookOver(let from):
            return .userTookOver(from: from, to: offset, distanceToEnd: target - offset)
        case .move(let next):
            entrance.advance(to: progress)
            if next != offset {
                clip.scroll(to: NSPoint(x: clip.bounds.minX, y: next))
                scroll.reflectScrolledClipView(clip)
            }
            path.moved(to: clip.bounds.minY, content: content, viewport: viewport)
            return nil
        }
    }

    /// 滚到最末时的偏移(内容不满一屏时停在顶上)
    private static func end(of scroll: NSScrollView) -> CGFloat {
        let insets = scroll.contentInsets
        return max(-insets.top, (scroll.documentView?.frame.height ?? 0) + insets.bottom - scroll.contentView.bounds.height)
    }
}

/// 塞在列表内容里的占位:不画东西、不接点击,只让 ScrollGlide 找得到滚动视图
struct ScrollGlideAnchor: NSViewRepresentable {
    let glide: ScrollGlide

    private final class Passthrough: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    func makeNSView(context: Context) -> NSView {
        let view = Passthrough()
        glide.anchor = view
        return view
    }

    func updateNSView(_ view: NSView, context: Context) { glide.anchor = view }
}
