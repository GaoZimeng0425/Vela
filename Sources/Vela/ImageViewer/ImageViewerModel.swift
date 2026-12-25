import AppKit
import StatusSurface
import SwiftUI

/// 页面那一侧:大图从哪儿来、收回到哪儿去
@MainActor
protocol ImageViewerHome: AnyObject {
    /// 原图此刻在窗口里的方框(窗口坐标,左下角原点);滚出屏幕或已经不在了 = nil
    func frameInWindow(of place: AttachmentPlace) -> CGRect?
    /// 大图开着、正停在这一张:原位那张先藏起来;nil = 都不藏
    func viewerDidShow(_ place: AttachmentPlace?)
    func viewerDidClose()
    /// 在访达里定位原文件
    func reveal(originalPath: String)
}

/// 一次打开从头到尾的状态
@MainActor
@Observable
final class ImageViewerModel {
    enum Phase {
        /// 还停在原位,等第一帧
        case arriving
        case open
        case closing
    }

    enum Load {
        case loading
        case loaded(ViewerPicture)
        case failed
    }

    let images: [ViewerImage]
    private(set) var index: Int
    private(set) var zoom = ImageZoom.fit
    private(set) var phase = Phase.arriving
    private(set) var viewport: CGSize
    private(set) var loads: [Int: Load] = [:]
    /// 当前这张的原文件还在时它在哪(后台查的)
    private(set) var revealable: URL?
    /// 起飞 / 降落的方框;nil = 不做位移,只淡入淡出
    private var landing: CGRect?

    /// 系统开了「减少动态效果」:不做位移,只淡入淡出
    let reducesMotion: Bool

    @ObservationIgnored private weak var home: (any ImageViewerHome)?
    @ObservationIgnored private let loader: any ViewerImageLoading
    @ObservationIgnored private let onClosed: () -> Void
    @ObservationIgnored private var tasks: [Int: Task<Void, Never>] = [:]
    @ObservationIgnored private var lookup: Task<Void, Never>?
    @ObservationIgnored private var closing: Task<Void, Never>?

    init(images: [ViewerImage], opening place: AttachmentPlace, viewport: CGSize, home: any ImageViewerHome,
         loader: any ViewerImageLoading, reducesMotion: Bool, onClosed: @escaping () -> Void) {
        self.images = images
        index = images.firstIndex { $0.place == place } ?? 0
        self.viewport = viewport
        self.home = home
        self.loader = loader
        self.reducesMotion = reducesMotion
        self.onClosed = onClosed
        landing = landingFrame()
    }

    // MARK: 显示

    var current: ViewerImage { images[index] }

    var isOpen: Bool { phase == .open }

    /// 「3 / 11」;只有一张不出
    var counter: String? { images.count > 1 ? "\(index + 1) / \(images.count)" : nil }

    /// 要画的几张:当前这张,开着时连同左右两张(翻页时一起滑)
    var pages: [Int] {
        guard isOpen else { return [index] }
        return (index - 1...index + 1).filter(images.indices.contains)
    }

    func picture(_ page: Int) -> ViewerPicture? {
        if case let .loaded(picture) = loads[page] { return picture }
        return nil
    }

    func frame(ofPage page: Int) -> CGRect {
        let stage = stage(page)
        guard page == index else {
            let slide = CGFloat(page - index) * (viewport.width + ImageViewerStyle.pageGap)
            return stage.frame(for: .fit).offsetBy(dx: slide, dy: 0)
        }
        let resting = stage.frame(for: zoom)
        return isOpen ? resting : landing ?? resting
    }

    /// 图本身画多大:填满方框、保持比例
    func drawnSize(ofPage page: Int) -> CGSize {
        stage(page).covering(frame(ofPage: page).size)
    }

    var imageOpacity: Double { isOpen || landing != nil ? 1 : 0 }

    /// 页面里的缩略图是圆角的,起飞和降落时跟它一致
    var cornerRadius: CGFloat { isOpen ? 0 : DesignTokens.Radius.md }

    private func stage(_ page: Int) -> ImageStage {
        let size = picture(page).map { CGSize(width: $0.image.width, height: $0.image.height) } ?? images[page].thumbnail.size
        return ImageStage(image: size, viewport: viewport)
    }

    // MARK: 开

    /// 第一帧(图还在原位)画出来之后调
    func arrive() {
        guard phase == .arriving else { return }
        withAnimation(landing == nil ? fade : ImageViewerStyle.motion(ImageViewerStyle.openSeconds)) {
            phase = .open
        }
        settle()
    }

    // MARK: 翻页

    func step(by delta: Int) {
        let target = min(max(index + delta, 0), images.count - 1)
        guard isOpen, target != index else { return }
        withAnimation(move) {
            index = target
            zoom = .fit
        }
        settle()
    }

    /// 停在当前这张:原位藏起来,取它和左右两张的原图,更远的放掉
    private func settle() {
        home?.viewerDidShow(reducesMotion ? nil : current.place)
        for page in tasks.keys where abs(page - index) > 1 {
            tasks.removeValue(forKey: page)?.cancel()
        }
        loads = loads.filter { abs($0.key - index) <= 1 }
        for page in [index, index + 1, index - 1] where images.indices.contains(page) && loads[page] == nil {
            load(page)
        }
        findOriginal()
    }

    /// 原文件在不在要查盘,网络盘会卡:放后台
    private func findOriginal() {
        lookup?.cancel()
        revealable = nil
        guard let path = current.originalPath else { return }
        lookup = Task { [weak self] in
            let url = await Task.detached { MessageAttachmentDisplay.revealableFile(atPath: path) }.value
            guard !Task.isCancelled else { return }
            self?.revealable = url
        }
    }

    func reveal() {
        if let path = current.originalPath { home?.reveal(originalPath: path) }
    }

    // MARK: 取图

    /// 当前这张没取到,点一下重试
    func retry() {
        guard case .failed = loads[index] else { return }
        load(index)
    }

    private func load(_ page: Int) {
        loads[page] = .loading
        let source = images[page].source
        tasks[page] = Task { [weak self, loader] in
            let picture = try? await loader.picture(from: source)
            guard !Task.isCancelled else { return }
            self?.loads[page] = picture.map(Load.loaded) ?? .failed
        }
    }

    // MARK: 缩放与平移

    /// 双击:在「适合窗口」和「放大」之间切换
    func toggleZoom(at point: CGPoint) {
        guard isOpen else { return }
        let stage = stage(index)
        withAnimation(move) {
            zoom = zoom.isZoomed ? .fit : stage.zoom(zoom, to: stage.fillScale, around: point)
        }
    }

    /// 触控板捏合:magnification 是这一下比上一下多放大几成
    func magnify(by magnification: CGFloat, at point: CGPoint) {
        guard isOpen else { return }
        zoom = stage(index).zoom(zoom, to: zoom.scale * (1 + magnification), around: point)
    }

    func pan(by delta: CGSize) {
        guard isOpen, zoom.isZoomed else { return }
        zoom = stage(index).pan(zoom, by: delta)
    }

    func resize(to size: CGSize) {
        guard size != viewport, size.width > 0, size.height > 0 else { return }
        viewport = size
        zoom = stage(index).clamped(zoom)
    }

    // MARK: 点按与收回

    /// 点图以外的黑底 = 关掉;点在图上不动
    func click(at point: CGPoint) {
        guard isOpen, !frame(ofPage: index).contains(point) else { return }
        close()
    }

    func close(lands wantsLanding: Bool = true) {
        guard phase != .closing else { return }
        landing = wantsLanding ? landingFrame() : nil
        let lands = landing != nil
        let seconds = lands ? ImageViewerStyle.closeSeconds : ImageViewerStyle.fadeSeconds
        withAnimation(lands ? ImageViewerStyle.motion(seconds) : fade) {
            phase = .closing
        }
        if !lands { home?.viewerDidClose() }
        cancelLoading()
        closing = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return } // 已经直接收掉了
            guard let self else { return }
            if lands { home?.viewerDidClose() }
            onClosed()
        }
    }

    /// 不走动画直接收:关窗、来审批。停掉所有在跑的,原位那张露出来
    func abandon() {
        phase = .closing
        closing?.cancel()
        cancelLoading()
        home?.viewerDidClose()
    }

    private func cancelLoading() {
        tasks.values.forEach { $0.cancel() }
        lookup?.cancel()
    }

    /// 原位在大图坐标里的方框;减少动态效果、原位滚出屏幕时没有
    private func landingFrame() -> CGRect? {
        guard !reducesMotion, let frame = home?.frameInWindow(of: images[index].place) else { return nil }
        let landing = ImageStage.viewportFrame(fromWindow: frame, viewport: viewport)
        return landing.intersects(CGRect(origin: .zero, size: viewport)) ? landing : nil
    }

    // MARK: 动效

    private var fade: Animation { .easeOut(duration: ImageViewerStyle.fadeSeconds) }

    private var move: Animation? { reducesMotion ? nil : ImageViewerStyle.motion(ImageViewerStyle.moveSeconds) }
}
