import AppKit
import StatusSurface
import SwiftUI

// 用户自己引起的一次性滚动(发出一句、点「回到最新」)怎么走(docs/design/chat-window.md「动效」)。
//
// 为什么自己一拍拍摆滚动视图,不用系统的动画:2026-12-26 探针(macOS 27、按需排版的列表)试了 `withAnimation` 里的
// `ScrollViewProxy.scrollTo`、`ScrollPosition.scrollTo` 和 `NSClipView.animator`,屏幕睡着时三种都停在原位不走
// (靠屏幕刷新推进,测试量不到,亮屏下的样子没量过)。自己摆:每拍重读「最末在哪」,走到一半目标变了接着走;
// 气泡进场用同一个进度,天然同一条曲线、同时走完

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

    /// 主线程卡了一下时一拍最多补这么多时间:宁可走得久一点,也不瞬移
    private static let longestStep: TimeInterval = 1.0 / 30
    /// 第一拍算走了多久
    private static let firstStep: TimeInterval = 1.0 / 120
    /// 惯性余拍过后这么久之内,偏移往回仍算它带的
    private static let momentumTail: TimeInterval = 0.1

    /// 正在走的这一段
    private struct Run {
        var path = GlidePath()
        var elapsed: TimeInterval = 0
        var previous: TimeInterval?
        var carriedUntil: TimeInterval = -.infinity
        /// 走到哪儿:nil 是走到最末
        var destination: (@MainActor (NSScrollView) -> CGFloat?)?
        let shouldContinue: @MainActor () -> Bool
        let end: @MainActor (Ending) -> Void
    }

    let entrance = SentEntrance()
    /// 节拍从哪儿来
    var makeClock: @MainActor () -> any GlideClock = { DisplayLinkClock() }
    /// 列表内容里的一个占位视图,靠它找到滚动视图
    weak var anchor: NSView?
    private var clock: (any GlideClock)?
    private var run: Run?
    private var liveScroll: NSObjectProtocol?
    private var wheelMonitor: Any?

    /// 消息列表的滚动视图
    var list: NSScrollView? { anchor?.enclosingScrollView }

    /// 能走动画:窗口在屏上、系统没开「减少动态效果」
    private var scrollView: NSScrollView? {
        guard !ReducedMotion.isOn(), let scroll = anchor?.enclosingScrollView, scroll.window?.isVisible == true else { return nil }
        return scroll
    }

    /// 开始走。走不了(见 scrollView)交回假,调用方照旧瞬时到位。`shouldContinue` 每拍问一次
    func start(entering id: Int? = nil, to destination: (@MainActor (NSScrollView) -> CGFloat?)? = nil,
               shouldContinue: @escaping @MainActor () -> Bool, end: @escaping @MainActor (Ending) -> Void) -> Bool {
        cancel()
        guard let scroll = scrollView, let anchor else { return false }
        if let id { entrance.begin(id) }
        hold(scroll)
        run = Run(destination: destination, shouldContinue: shouldContinue, end: end)
        watchHand(on: scroll)
        let clock = makeClock()
        self.clock = clock
        clock.start(on: anchor) { [weak self] time in self?.tick(at: time) }
        return true
    }

    /// 停下:气泡直接到位
    func cancel() {
        clock?.stop()
        clock = nil
        run = nil
        liveScroll.map(NotificationCenter.default.removeObserver)
        liveScroll = nil
        wheelMonitor.map(NSEvent.removeMonitor)
        wheelMonitor = nil
        entrance.finish()
    }

    /// 走着时的一个滚轮事件:用户新拨的一下就交给他,惯性余拍记一笔(它带出来的位移不算用户)。交回怎么处置这个事件
    @discardableResult
    func wheel(_ input: WheelInput) -> WheelInput.Verdict {
        guard let current = run else { return .ignore }
        var input = input
        input.bothWays = current.destination != nil // 跳到某一句时两个方向的拨动都算接手
        switch input.verdict {
        case .takeOver: handTookOver()
        case .swallow:
            let until = (run?.previous ?? 0) + Self.momentumTail
            run?.carriedUntil = until
        case .ignore: break
        }
        return input.verdict
    }

    /// 监听到的一个滚轮事件吞不吞:别的窗口的不管
    func swallows(window: NSWindow?, at point: NSPoint, phase: NSEvent.Phase, momentum: NSEvent.Phase, delta: CGSize) -> Bool {
        guard let scroll = anchor?.enclosingScrollView, window === scroll.window else { return false }
        let input = WheelInput(phase: phase, momentum: momentum, deltaX: delta.width, deltaY: delta.height,
                               onList: WheelInput.reaches(scroll, at: point))
        return wheel(input) == .swallow
    }

    private func finish(_ ending: Ending) {
        guard let end = run?.end else { return }
        cancel()
        end(ending)
    }

    /// 手搭上来了,列表还没挪
    private func handTookOver() {
        guard let scroll = anchor?.enclosingScrollView else { return finish(.arrived) }
        let offset = scroll.contentView.bounds.minY
        finish(.userTookOver(from: offset, to: offset, distanceToEnd: Self.end(of: scroll) - offset))
    }

    private func tick(at time: TimeInterval) {
        guard let current = run else { return }
        guard let scroll = anchor?.enclosingScrollView, current.shouldContinue() else { return finish(.arrived) }
        let step = current.previous.map { min(max(0, time - $0), Self.longestStep) } ?? Self.firstStep
        run?.elapsed += step
        run?.previous = max(time, current.previous ?? time) // 节拍换路(链接与定时器)时时刻可能略往回
        let fraction = (current.elapsed + step) / DesignTokens.Motion.travelDuration
        let progress = fraction >= 1 ? 1 : DesignTokens.Motion.travelCurve.value(at: fraction)
        if let ending = advance(scroll, to: progress, at: time) { return finish(ending) }
        if fraction >= 1 { finish(.arrived) }
    }

    /// 走一拍;用户接手了交回收场
    private func advance(_ scroll: NSScrollView, to progress: CGFloat, at time: TimeInterval) -> Ending? {
        scroll.layoutSubtreeIfNeeded()
        guard var path = run?.path else { return nil }
        let clip = scroll.contentView
        let content = scroll.documentView?.frame.height ?? 0
        let offset = clip.bounds.minY
        var target = Self.end(of: scroll)
        if let destination = run?.destination {
            guard let wanted = destination(scroll) else { return .arrived } // 目标那一行不在了
            target = Self.clamped(wanted, in: scroll)
        }
        let viewport = clip.bounds.height - scroll.contentInsets.top - scroll.contentInsets.bottom
        // 走向某一句时可能是往上走,系统改估值带出来的往回认不准,只认手势与滚轮
        let carried = run?.destination != nil || time <= (run?.carriedUntil ?? -.infinity)
        switch path.step(offset: offset, target: target, content: content, viewport: viewport, progress: progress, carried: carried) {
        case .userTookOver(let from):
            return .userTookOver(from: from, to: offset, distanceToEnd: target - offset)
        case .move(let next):
            entrance.advance(to: progress)
            if next != offset {
                clip.scroll(to: NSPoint(x: clip.bounds.minX, y: next))
                scroll.reflectScrolledClipView(clip)
            }
            path.moved(to: clip.bounds.minY, content: content, viewport: viewport)
            run?.path = path
            return nil
        }
    }

    /// 认出用户的手:手指搭上来(触控板手势、拖滚动条),或在列表上拨了滚轮。偏移自己往回也认(GlidePath),
    /// 但用户翻的那一下常带着按需排版的估值一起变,单靠偏移认不准
    private func watchHand(on scroll: NSScrollView) {
        liveScroll = NotificationCenter.default.addObserver(forName: NSScrollView.willStartLiveScrollNotification,
                                                            object: scroll, queue: nil) { [weak self] _ in
            MainActor.assumeIsolated { self?.handTookOver() }
        }
        wheelMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            let swallowed = MainActor.assumeIsolated {
                self?.swallows(window: event.window, at: event.locationInWindow, phase: event.phase, momentum: event.momentumPhase,
                               delta: CGSize(width: event.scrollingDeltaX, height: event.scrollingDeltaY)) ?? false
            }
            return swallowed ? nil : event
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

    /// 直接摆到 `offset`(超出滚得到的范围就停在头上)
    static func place(_ scroll: NSScrollView, at offset: CGFloat) {
        let clip = scroll.contentView
        let next = clamped(offset, in: scroll)
        guard abs(next - clip.bounds.minY) > 0.5 else { return }
        clip.scroll(to: NSPoint(x: clip.bounds.minX, y: next))
        scroll.reflectScrolledClipView(clip)
    }

    static func isAtEnd(_ scroll: NSScrollView) -> Bool {
        end(of: scroll) - scroll.contentView.bounds.minY <= ChatScrollFollow.atEndTolerance
    }

    private static func clamped(_ offset: CGFloat, in scroll: NSScrollView) -> CGFloat {
        min(max(offset, -scroll.contentInsets.top), end(of: scroll))
    }

    /// 滚到最末时的偏移(内容不满一屏时停在顶上)
    private static func end(of scroll: NSScrollView) -> CGFloat {
        let insets = scroll.contentInsets
        return max(-insets.top, (scroll.documentView?.frame.height ?? 0) + insets.bottom - scroll.contentView.bounds.height)
    }
}

/// 塞在列表内容里的占位:不画东西、不接点击,只让 ScrollGlide 找得到滚动视图
final class ScrollGlideAnchorView: NSView {
    let glide: ScrollGlide

    init(glide: ScrollGlide) {
        self.glide = glide
        super.init(frame: .zero)
        glide.anchor = self
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("不从归档里建") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

struct ScrollGlideAnchor: NSViewRepresentable {
    let glide: ScrollGlide

    func makeNSView(context: Context) -> ScrollGlideAnchorView { ScrollGlideAnchorView(glide: glide) }

    func updateNSView(_ view: ScrollGlideAnchorView, context: Context) { glide.anchor = view }
}
