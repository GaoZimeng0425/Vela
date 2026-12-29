import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// 指点取图的压缩(ADR-0049 第三轮真机反馈):长边压到 1600 像素以内再编 JPEG——圈选、截图两条取图路
/// 都过这里,几张大图不把请求撑爆(DSH 归一到 2048²,这里取更小的 1600)。本来就不超的原样返回,不重编
enum PointingImage {
    /// 长边上限(像素)
    static let maxSide: CGFloat = 1600
    /// 重编 JPEG 的质量;只缩大图时用到
    private static let quality = 0.8

    /// 超过 `maxSide` 的缩到长边以内;压不动(读不出画面、编不出 JPEG)原样返回,取图不因压缩失败而失败
    static func compressedJPEG(_ jpeg: Data) -> Data {
        guard let source = CGImageSourceCreateWithData(jpeg as CFData, nil),
              let size = pixelSize(of: source), CGFloat(max(size.width, size.height)) > maxSide else { return jpeg }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: Int(maxSide),
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return jpeg }
        let out = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else {
            return jpeg
        }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return jpeg }
        return out as Data
    }

    private static func pixelSize(of source: CGImageSource) -> (width: Int, height: Int)? {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int else { return nil }
        return (width, height)
    }
}
