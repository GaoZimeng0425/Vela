import CoreGraphics

// 看大图的几何(纯函数;坐标 = 窗口左上角为原点、向下为正)

/// 此刻的缩放:scale 1 = 正好适合窗口;offset = 图中心离窗口中心多远
struct ImageZoom: Equatable, Sendable {
    var scale: CGFloat = 1
    var offset: CGSize = .zero

    static let fit = ImageZoom()

    var isZoomed: Bool { scale > 1 }
}

/// 一张图放在一个窗口里:适合窗口多大、放大多少、能拖到哪儿
struct ImageStage: Equatable, Sendable {
    /// 双击至少放大到这么多倍
    static let minimumFillScale: CGFloat = 2
    static let maximumScale: CGFloat = 6
    /// 缩到离「适合窗口」只差这么一点就算回去了
    static let fitTolerance: CGFloat = 0.01

    /// 图的尺寸:只用它的宽高比
    let image: CGSize
    let viewport: CGSize

    /// 整张图都放得下的最大尺寸
    var fitted: CGSize {
        guard image.width > 0, image.height > 0, viewport.width > 0, viewport.height > 0 else { return .zero }
        let ratio = min(viewport.width / image.width, viewport.height / image.height)
        return CGSize(width: image.width * ratio, height: image.height * ratio)
    }

    /// 双击放大的倍数:至少铺满窗口,且不小于 2 倍
    var fillScale: CGFloat {
        let size = fitted
        guard size.width > 0, size.height > 0 else { return Self.minimumFillScale }
        return max(viewport.width / size.width, viewport.height / size.height, Self.minimumFillScale)
    }

    func frame(for zoom: ImageZoom) -> CGRect {
        let size = scaledSize(zoom.scale)
        return CGRect(x: (viewport.width - size.width) / 2 + zoom.offset.width,
                      y: (viewport.height - size.height) / 2 + zoom.offset.height,
                      width: size.width, height: size.height)
    }

    /// 按原比例填满 `box` 要画多大(多出来的裁掉)。起飞和降落时方框是缩略图那块裁过的,图不能跟着压扁
    func covering(_ box: CGSize) -> CGSize {
        guard image.width > 0, image.height > 0 else { return box }
        let ratio = max(box.width / image.width, box.height / image.height)
        return CGSize(width: image.width * ratio, height: image.height * ratio)
    }

    /// 缩放到 scale 倍,point 底下的那一点尽量不动;缩到底就回到适合窗口
    func zoom(_ zoom: ImageZoom, to scale: CGFloat, around point: CGPoint) -> ImageZoom {
        // 细长的图铺满窗口可能就要超过上限,上限跟着放宽
        let target = min(max(scale, 1), max(Self.maximumScale, fillScale))
        guard target > 1 + Self.fitTolerance else { return .fit }
        let pointer = CGSize(width: point.x - viewport.width / 2, height: point.y - viewport.height / 2)
        let growth = target / zoom.scale
        return clamped(ImageZoom(scale: target, offset: CGSize(
            width: pointer.width - (pointer.width - zoom.offset.width) * growth,
            height: pointer.height - (pointer.height - zoom.offset.height) * growth)))
    }

    func pan(_ zoom: ImageZoom, by delta: CGSize) -> ImageZoom {
        clamped(ImageZoom(scale: zoom.scale, offset: CGSize(width: zoom.offset.width + delta.width,
                                                            height: zoom.offset.height + delta.height)))
    }

    /// 平移夹在边界内:图比窗口大多少就能拖多少,不露出图外的黑边;比窗口小的那个方向居中不动
    func clamped(_ zoom: ImageZoom) -> ImageZoom {
        let size = scaledSize(zoom.scale)
        let limitX = max(0, (size.width - viewport.width) / 2)
        let limitY = max(0, (size.height - viewport.height) / 2)
        return ImageZoom(scale: zoom.scale, offset: CGSize(width: min(max(zoom.offset.width, -limitX), limitX),
                                                           height: min(max(zoom.offset.height, -limitY), limitY)))
    }

    private func scaledSize(_ scale: CGFloat) -> CGSize {
        let size = fitted
        return CGSize(width: size.width * scale, height: size.height * scale)
    }

    /// AppKit 窗口坐标(左下角原点)里的方框换成大图的坐标;大图盖满整个窗口,只差上下翻转
    static func viewportFrame(fromWindow frame: CGRect, viewport: CGSize) -> CGRect {
        CGRect(x: frame.minX, y: viewport.height - frame.maxY, width: frame.width, height: frame.height)
    }
}

/// 双指横扫翻页:手指从落下到抬起(含惯性)最多翻一张
struct PageSwipe {
    private var travelled = CGSize.zero
    private var turned = false

    /// 返回要翻几张:1 = 下一张,-1 = 上一张,0 = 还不翻
    mutating func move(by delta: CGSize) -> Int {
        travelled.width += delta.width
        travelled.height += delta.height
        guard !turned, abs(travelled.width) >= ImageViewerStyle.swipeDistance, abs(travelled.width) > abs(travelled.height) else { return 0 }
        turned = true
        return travelled.width < 0 ? 1 : -1
    }
}
