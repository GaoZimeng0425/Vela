import AppKit
import SwiftUI

/// 看大图的「原位」:页面里能点开的缩略图各自登记在这儿。点哪张,就把同一组(同一条消息,或草稿)的凑成翻页列表;
/// 收回时按它登记的视图现问位置
@MainActor
@Observable
final class AttachmentGallery: ImageViewerHome {
    private struct Entry {
        let image: ViewerImage
        let order: Int
        weak var view: NSView?
    }

    /// 大图正停在这一张上:原位先藏起来
    private(set) var concealed: AttachmentPlace?

    /// 在访达里定位一个文件;测试换掉,不真开访达
    @ObservationIgnored var show: @MainActor (URL) -> Void = { NSWorkspace.shared.activateFileViewerSelecting([$0]) }
    @ObservationIgnored private var entries: [AttachmentPlace: Entry] = [:]
    @ObservationIgnored let viewer: ImageViewerCenter

    init(viewer: ImageViewerCenter) {
        self.viewer = viewer
    }

    func register(_ image: ViewerImage, order: Int, view: NSView) {
        entries[image.place] = Entry(image: image, order: order, view: view)
    }

    func unregister(_ place: AttachmentPlace, view: NSView) {
        if entries[place]?.view === view { entries[place] = nil }
    }

    /// 点缩略图
    func open(_ place: AttachmentPlace) {
        guard let window = entries[place]?.view?.window else { return }
        let images = entries.values
            .filter { $0.view?.window === window && $0.image.place.sharesPages(with: place) }
            .sorted { $0.order < $1.order }
            .map(\.image)
        viewer.present(images, opening: place, from: self, in: window)
    }

    // MARK: ImageViewerHome

    func frameInWindow(of place: AttachmentPlace) -> CGRect? {
        guard let view = entries[place]?.view, view.window != nil, view.visibleRect.intersects(view.bounds) else { return nil }
        return view.convert(view.bounds, to: nil)
    }

    func viewerDidShow(_ place: AttachmentPlace?) {
        concealed = place
    }

    func viewerDidClose() {
        concealed = nil
    }

    /// 查盘放后台(网络盘会卡);原文件不在了就什么都不做
    func reveal(originalPath: String) {
        Task {
            let url = await Task.detached { MessageAttachmentDisplay.revealableFile(atPath: originalPath) }.value
            if let url { show(url) }
        }
    }
}

extension EnvironmentValues {
    /// 对话窗口给缩略图的;没给(设置里的界面预览)的地方点图不开大图
    @Entry var attachmentGallery: AttachmentGallery?
}

/// 缩略图背后的一块空视图:要它此刻在窗口里的位置时现问
struct GalleryAnchor: NSViewRepresentable {
    let gallery: AttachmentGallery
    let image: ViewerImage
    let order: Int

    final class AnchorView: NSView {
        weak var gallery: AttachmentGallery?
        var place: AttachmentPlace?
    }

    func makeNSView(context _: Context) -> AnchorView { AnchorView() }

    func updateNSView(_ view: AnchorView, context _: Context) {
        if let old = view.place, old != image.place { view.gallery?.unregister(old, view: view) }
        view.gallery = gallery
        view.place = image.place
        gallery.register(image, order: order, view: view)
    }

    static func dismantleNSView(_ view: AnchorView, coordinator _: ()) {
        if let place = view.place { view.gallery?.unregister(place, view: view) }
    }
}

/// 一块能点开大图的缩略图:点按、右键与读屏的「在访达中显示」、登记原位。气泡里的与待发的共用
struct OpensImageViewer: ViewModifier {
    let gallery: AttachmentGallery
    let image: ViewerImage
    let order: Int
    /// 原文件在不在(调用方在后台查好);不在就没有访达那一项
    let canReveal: Bool
    let label: String

    func body(content: Content) -> some View {
        Button { gallery.open(image.place) } label: {
            content.background(GalleryAnchor(gallery: gallery, image: image, order: order))
        }
        .buttonStyle(.plain)
        .opacity(gallery.concealed == image.place ? 0 : 1)
        .contextMenu {
            if canReveal { Button("在访达中显示", action: reveal) }
        }
        .accessibilityLabel(label)
        .accessibilityHint("查看大图")
        .accessibilityActions {
            if canReveal { Button("在访达中显示", action: reveal) }
        }
    }

    private func reveal() {
        if let path = image.originalPath { gallery.reveal(originalPath: path) }
    }
}
