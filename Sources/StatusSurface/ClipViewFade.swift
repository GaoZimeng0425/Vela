import AppKit

/// 滚动区的边缘(DESIGN.md「滚动区的边缘」)在 AppKit 滚动视图上的同一套:SwiftUI 的 `scrollFade` 够不到里面的滚动位置。
/// 只遮内容那一层(clip view),滚动条不跟着淡。只管上下。
///
/// `clear` 给出一块要读得清的地方(文档坐标):渐隐收到它外面为止,正在打字的那一行不会落在渐隐里。
/// 滚动与尺寸变化自己听;内容或光标变了叫一次 `refresh`。
@MainActor
public final class ClipViewFade: NSObject {
    private weak var scroll: NSScrollView?
    private let clear: () -> NSRect?
    private let gradient = CAGradientLayer()
    /// 此刻上下各渐隐多长
    public private(set) var amounts = ScrollFadeAmounts()

    public init(_ scroll: NSScrollView, clear: @escaping () -> NSRect? = { nil }) {
        self.scroll = scroll
        self.clear = clear
        super.init()
        gradient.colors = [CGColor.clear, CGColor.black, CGColor.black, CGColor.clear]
        let clip = scroll.contentView
        clip.wantsLayer = true
        clip.postsBoundsChangedNotifications = true
        clip.postsFrameChangedNotifications = true
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(refresh), name: NSView.boundsDidChangeNotification, object: clip)
        center.addObserver(self, selector: #selector(refresh), name: NSView.frameDidChangeNotification, object: clip)
        // 没有内容视图时不听:object 给 nil 会听到全应用每一个视图的尺寸变化
        if let document = scroll.documentView {
            document.postsFrameChangedNotifications = true
            center.addObserver(self, selector: #selector(refresh), name: NSView.frameDidChangeNotification, object: document)
        }
    }

    @objc public func refresh() {
        guard let clip = scroll?.contentView, let document = scroll?.documentView else { return }
        let visible = clip.bounds
        var next = ScrollFadeAmounts(offset: visible.origin, content: document.frame.size, container: visible.size,
                                     insets: .init(), length: ScrollFade.length)
        // 只让开眼前看得见的:那一块整个滚出去了,它那一侧照常渐隐
        if let kept = clear() {
            if kept.maxY > visible.minY { next.top = min(next.top, max(0, kept.minY - visible.minY).rounded(.down)) }
            if kept.minY < visible.maxY { next.bottom = min(next.bottom, max(0, visible.maxY - kept.maxY).rounded(.down)) }
        }
        amounts = next
        apply(to: clip)
    }

    private func apply(to clip: NSClipView) {
        let height = clip.bounds.height
        guard height > 0, amounts.top > 0 || amounts.bottom > 0 else {
            clip.layer?.mask = nil
            return
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true) // 跟手,不要图层自带的过渡
        gradient.frame = clip.bounds // 图层坐标跟着滚动走
        gradient.locations = [0, NSNumber(value: amounts.top / height), NSNumber(value: 1 - amounts.bottom / height), 1]
        gradient.startPoint = CGPoint(x: 0.5, y: 0)
        gradient.endPoint = CGPoint(x: 0.5, y: 1)
        clip.layer?.mask = gradient
        CATransaction.commit()
    }
}
