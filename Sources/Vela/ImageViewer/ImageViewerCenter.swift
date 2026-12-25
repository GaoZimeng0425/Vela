import AppKit
import SwiftUI

/// 每扇对话窗口一个看大图的入口。大图层直接加在窗口的框架视图上、压在标题栏上面:
/// 从 SwiftUI 里叠一层盖不住标题栏
@MainActor
final class ImageViewerCenter {
    private(set) var model: ImageViewerModel?
    private var overlay: ImageViewerOverlay?
    private var monitor: Any?
    private var holdsEscape = false
    private let loader: any ViewerImageLoading

    /// 大图开着时让出全局的 Esc(回话时它是打断热键,不让的话大图收不到);让与还严格配对,见 holdEscape / releaseEscape
    var yieldEscape: (Bool) -> Void = { _ in }
    /// 此刻能不能开(有审批在等时不开)
    var canOpen: () -> Bool = { true }
    /// 系统开了「减少动态效果」
    var reducesMotion: () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    init(loader: any ViewerImageLoading = ViewerImageLoader()) {
        self.loader = loader
    }

    /// 从打开到完全收回都算
    var isPresented: Bool { model != nil }

    func present(_ images: [ViewerImage], opening place: AttachmentPlace, from home: any ImageViewerHome, in window: NSWindow) {
        guard model == nil, !images.isEmpty, window.attachedSheet == nil, canOpen(),
              let canvas = window.contentView?.superview else { return }
        weak var opened: ImageViewerModel? // 弱引用:收尾闭包存在 model 里,强捕获就成环
        let model = ImageViewerModel(images: images, opening: place, viewport: canvas.bounds.size, home: home, loader: loader,
                                     reducesMotion: reducesMotion()) { [weak self] in
            if self?.model === opened { self?.dismiss() }
        }
        opened = model
        self.model = model
        holdEscape()
        overlay = ImageViewerOverlay(model: model, on: canvas, in: window)
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let taken = MainActor.assumeIsolated { self?.handleKeyDown(event) ?? false }
            return taken ? nil : event
        }
    }

    /// 带动画收回;`lands` 为假时不飞回原位,原地淡出
    func close(lands: Bool = true) {
        model?.close(lands: lands)
    }

    /// 大图开着才让,已经让着的不重复让。窗口重新拿到键盘时调
    func holdEscape() {
        guard isPresented, !holdsEscape else { return }
        holdsEscape = true
        yieldEscape(true)
    }

    /// 让着才还。窗口没了键盘时调:在别处按 Esc 照旧打断 Agent
    func releaseEscape() {
        guard holdsEscape else { return }
        holdsEscape = false
        yieldEscape(false)
    }

    /// 立刻收掉:关窗、来审批
    func dismissNow() {
        guard let model else { return }
        model.abandon()
        dismiss()
    }

    private func dismiss() {
        guard model != nil else { return }
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        overlay?.remove()
        overlay = nil
        model = nil
        releaseEscape()
    }

    /// 大图开着时键盘归它:左右翻页、Esc 关掉,别的单键一律吃掉。带 ⌘ / ⌃ / ⌥ 的照常走菜单,
    /// 只有改草稿的 ⌘V、⌘X、⌘Z、⇧⌘Z 也吃掉(草稿这时看不见)。返回 true = 已处理,别再往下传
    func handleKeyDown(_ event: NSEvent) -> Bool {
        guard let model, let overlay, event.window === overlay.window else { return false }
        let modifiers = event.modifierFlags.intersection([.command, .control, .option])
        guard modifiers.isEmpty else {
            return modifiers == .command && ["v", "x", "z"].contains(event.charactersIgnoringModifiers?.lowercased())
        }
        switch event.charactersIgnoringModifiers {
        case "\u{1B}": model.close()
        case "\u{F702}": model.step(by: -1)
        case "\u{F703}": model.step(by: 1)
        default: break
        }
        return true
    }
}

/// 大图层的承载视图(单独一个类型,测试认得出它)
final class ImageViewerHostView: NSHostingView<ImageViewerView> {}

/// 盖在窗口最上面的那一层
@MainActor
private final class ImageViewerOverlay {
    private(set) weak var window: NSWindow?
    private weak var previousResponder: NSResponder?
    private let view: ImageViewerHostView
    private let wasMovable: Bool
    /// 全屏时系统把标题栏挪进另一个窗口、浮在主窗口上面:大图开着时让它透明
    private weak var detachedTitlebar: NSWindow?

    init(model: ImageViewerModel, on canvas: NSView, in window: NSWindow) {
        // 图底的纸色按窗口此刻的外观取;大图层自己固定深色(黑底两种外观一样)
        var paper = NSColor.clear
        window.effectiveAppearance.performAsCurrentDrawingAppearance {
            paper = NSColor.windowBackgroundColor.usingColorSpace(.sRGB) ?? .clear
        }
        let host = ImageViewerHostView(rootView: ImageViewerView(model: model, paper: Color(nsColor: paper)))
        host.safeAreaRegions = []
        host.sizingOptions = []
        host.appearance = NSAppearance(named: .darkAqua)
        host.frame = canvas.bounds
        host.autoresizingMask = [.width, .height]
        previousResponder = window.firstResponder
        // 大图开着时拖动是平移图,不是挪窗口
        wasMovable = window.isMovable
        window.isMovable = false
        canvas.addSubview(host, positioned: .above, relativeTo: nil)
        view = host
        self.window = window
        if let titlebar = window.standardWindowButton(.closeButton)?.window, titlebar !== window {
            titlebar.alphaValue = 0
            detachedTitlebar = titlebar
        }
    }

    func remove() {
        view.removeFromSuperview()
        window?.isMovable = wasMovable
        detachedTitlebar?.alphaValue = 1
        if let previousResponder { window?.makeFirstResponder(previousResponder) }
    }
}
