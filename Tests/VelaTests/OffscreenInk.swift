import AppKit
import SwiftUI
import Testing

/// 把视图离屏画一遍,量底是什么颜色、字对底有多清楚。
/// 毛玻璃离屏画不出模糊,只画得出它自己的底色:桌面透上来以后的对比度要上屏量(AppearanceSnapshotTests)。
/// 系统玻璃(RaisedGlassCard)上的主色与系统色也量不了:那里先画一块白的或黑的底模,颜色由图层上的滤镜(`vibrantColorMatrix`)
/// 在上屏合成时才加,离屏出图不跑滤镜。所以离屏图里审批卡的 ✕ 与 ✓ 是白的,不是颜色写错
@MainActor
struct OffscreenInk {
    struct Pixel: Hashable {
        let red: Int, green: Int, blue: Int

        /// WCAG 的相对亮度,0(黑)到 1(白)
        var luminance: Double {
            func linear(_ value: Int) -> Double {
                let part = Double(value) / 255
                return part <= 0.04045 ? part / 12.92 : pow((part + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue)
        }

        func contrast(to other: Pixel) -> Double {
            let (one, two) = (luminance, other.luminance)
            return (max(one, two) + 0.05) / (min(one, two) + 0.05)
        }
    }

    /// 占得最多的颜色就是底
    let background: Pixel
    /// 对底最清楚的那个像素:字最粗的一笔正中,没被抗锯齿冲淡
    let ink: Pixel
    let contrast: Double

    /// `region` 是要量的那一块(点,原点在左上角);不给就量整张
    init(_ view: NSView, in region: CGRect? = nil) throws {
        view.layoutSubtreeIfNeeded()
        let picture = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: picture)
        try self.init(picture, scale: CGFloat(picture.pixelsWide) / view.bounds.width, in: region ?? view.bounds)
    }

    init(_ picture: NSBitmapImageRep, scale: CGFloat, in region: CGRect) throws {
        // 整张画进一块 sRGB 的缓冲再读字节:逐点问 `colorAt` 一扇窗要占主线程几秒,同时跑的别的测试会等超时
        let width = picture.pixelsWide, height = picture.pixelsHigh
        let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                             space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(try #require(picture.cgImage), in: CGRect(x: 0, y: 0, width: width, height: height))
        let bytes = try #require(context.data).bindMemory(to: UInt8.self, capacity: width * height * 4)
        var counts: [UInt32: Int] = [:]
        for y in Int(region.minY * scale)..<min(height, Int(region.maxY * scale)) {
            for x in Int(region.minX * scale)..<min(width, Int(region.maxX * scale)) {
                let at = (y * width + x) * 4
                guard bytes[at + 3] == 255 else { continue }
                counts[UInt32(bytes[at]) << 16 | UInt32(bytes[at + 1]) << 8 | UInt32(bytes[at + 2]), default: 0] += 1
            }
        }
        func pixel(_ packed: UInt32) -> Pixel { Pixel(red: Int(packed >> 16), green: Int(packed >> 8 & 255), blue: Int(packed & 255)) }
        let background = pixel(try #require(counts.max { $0.value < $1.value }?.key, "这一块里一个不透明的像素都没有"))
        self.background = background
        ink = counts.keys.map(pixel).max { $0.contrast(to: background) < $1.contrast(to: background) } ?? background
        contrast = ink.contrast(to: background)
    }

    /// 一张 SwiftUI 视图,按给的外观画
    static func of(_ view: some View, size: CGSize, dark: Bool, in region: CGRect? = nil) throws -> OffscreenInk {
        _ = NSApplication.shared
        let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height))
        host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        host.frame = NSRect(origin: .zero, size: size)
        return try OffscreenInk(host, in: region)
    }
}
