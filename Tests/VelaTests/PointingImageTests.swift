import CoreGraphics
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import Vela

/// 指点取图的压缩(ADR-0049 第三轮真机反馈):长边压到 1600 像素以内,圈选、截图两条取图路都过它
@Suite("PointingImage", .timeLimit(.minutes(1)))
struct PointingImageTests {
    /// 合成一张指定尺寸的 JPEG
    private func jpeg(width: Int, height: Int) throws -> Data {
        let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(gray: 0.5, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try #require(context.makeImage()), nil)
        #expect(CGImageDestinationFinalize(destination))
        return data as Data
    }

    private func pixelSize(of data: Data) throws -> (width: Int, height: Int) {
        let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        let properties = try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        return (try #require(properties[kCGImagePropertyPixelWidth] as? Int),
                try #require(properties[kCGImagePropertyPixelHeight] as? Int))
    }

    @Test("4000×3000 的合成 JPEG:长边压到 1600 以内,仍是解得开的 JPEG")
    func largeImageCompressed() throws {
        let original = try jpeg(width: 4000, height: 3000)
        let compressed = PointingImage.compressedJPEG(original)
        #expect(compressed != original)
        let size = try pixelSize(of: compressed)
        #expect(max(size.width, size.height) <= Int(PointingImage.maxSide))
        #expect(min(size.width, size.height) <= 1200) // 4000×3000 等比缩到 1600×1200
    }

    @Test("本来就不超的图原样返回,不重编")
    func smallImageUntouched() throws {
        let original = try jpeg(width: 800, height: 600)
        #expect(PointingImage.compressedJPEG(original) == original)
    }

    @Test("读不出画面的数据原样返回,不炸取图路")
    func undecodableUntouched() {
        let junk = Data("不是一张图".utf8)
        #expect(PointingImage.compressedJPEG(junk) == junk)
    }
}
