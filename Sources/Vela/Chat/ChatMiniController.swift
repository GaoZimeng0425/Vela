import AppKit
import Session
import SwiftUI

/// 对话小卡的窗口:对话窗口关着、打字的那一轮还在跑时出,开窗或跑完就收。
/// 按住任何一处拖动,位置记住(重启照旧);点一下展开对话窗口。不夺焦,也绝不成为 key(同任务面板的窗口)
@MainActor
final class ChatMiniController: NSObject {
    private static let autosaveName = "VelaChatMini"
    /// 第一次出现时离屏幕右下角多远
    private static let screenMargin: CGFloat = 20

    private let feed: ChatFeed
    private let questions: QuestionCenter
    private let isWanted: @MainActor () -> Bool
    private let open: @MainActor () -> Void
    private var panel: ChatMiniPanel?

    /// - Parameters:
    ///   - isWanted: 现在该不该出;变了要叫 `refresh`
    ///   - open: 展开对话窗口
    init(feed: ChatFeed, questions: QuestionCenter, isWanted: @escaping @MainActor () -> Bool, open: @escaping @MainActor () -> Void) {
        self.feed = feed
        self.questions = questions
        self.isWanted = isWanted
        self.open = open
        super.init()
        // 整个应用隐藏(⌘H)时对话窗口也看不见,算关着
        for name in [NSApplication.didHideNotification, NSApplication.didUnhideNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(refresh), name: name, object: nil)
        }
    }

    @objc func refresh() {
        guard isWanted() != (panel?.isVisible ?? false) else { return }
        if isWanted() { show() } else { hide() }
    }

    private func show() {
        let panel = self.panel ?? ChatMiniPanel()
        let host = ChatMiniHostingView(rootView: ChatMiniLiveCard(feed: feed, questions: questions, open: open))
        host.onClick = open
        panel.contentView = host
        panel.setContentSize(host.fittingSize)
        if self.panel == nil {
            self.panel = panel
            if !panel.setFrameUsingName(Self.autosaveName) { moveToCorner(panel) }
            panel.setContentSize(host.fittingSize)
            panel.setFrameAutosaveName(Self.autosaveName)
        }
        // 上次停的那块屏不在了
        let center = NSPoint(x: panel.frame.midX, y: panel.frame.midY)
        if !NSScreen.screens.contains(where: { $0.frame.contains(center) }) { moveToCorner(panel) }
        panel.orderFrontRegardless()
        DispatchQueue.main.async { panel.invalidateShadow() } // 透明窗口的阴影等卡画完再算
    }

    /// 收起时连内容一起撤:看不见时不跟着消息列表重画
    private func hide() {
        panel?.orderOut(nil)
        panel?.contentView = nil
    }

    private func moveToCorner(_ panel: NSPanel) {
        guard let visible = (panel.screen ?? NSScreen.main)?.visibleFrame else { return }
        panel.setFrameOrigin(NSPoint(x: visible.maxX - panel.frame.width - Self.screenMargin, y: visible.minY + Self.screenMargin))
    }
}

private final class ChatMiniPanel: NSPanel {
    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        title = "Vela 对话小卡" // 给读屏与窗口列表认
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        level = ChatWindowController.pinnedLevel // 与置顶的对话窗口同一层:在别的应用上面,放行卡仍盖得住它
        collectionBehavior = ChatWindowController.pinnedBehavior
        hidesOnDeactivate = false // Vela 平时不在前台
        canHide = false // ⌘H 藏了对话窗口,小卡正该出来
        allowsToolTipsWhenApplicationIsInactive = true
        isReleasedWhenClosed = false
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// 整张卡既能点又能拖:按下后挪开了几个点才算拖,没挪就松手是点。
/// 不用 SwiftUI 的按钮:它会吞掉拖动,窗口挪不了
private final class ChatMiniHostingView: NSHostingView<ChatMiniLiveCard> {
    private static let dragThreshold: CGFloat = 4
    var onClick: (@MainActor () -> Void)?
    private var pressed: NSEvent?

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { frame.contains(point) ? self : nil }

    override func mouseDown(with event: NSEvent) { pressed = event }

    override func mouseDragged(with event: NSEvent) {
        guard let start = pressed else { return }
        let from = start.locationInWindow, now = event.locationInWindow
        guard hypot(now.x - from.x, now.y - from.y) > Self.dragThreshold else { return }
        pressed = nil
        window?.performDrag(with: start)
    }

    override func mouseUp(with event: NSEvent) {
        guard pressed != nil else { return }
        pressed = nil
        onClick?()
    }
}
