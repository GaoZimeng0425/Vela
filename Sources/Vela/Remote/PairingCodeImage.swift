import AppKit
import CoreImage
import RemoteBridge
import StatusSurface

/// 「手机」页上的配对二维码怎么出图(ADR-0036 第 3.7 节):配对码原文 → 白底位图,四周留静区,
/// 每个模块整数个像素(放大也不糊)。出码本身在 `RemoteBridge` 的 `QrCode`,这里只管画成页面上用的图
enum PairingCodeImage {

    /// 每个模块几个点:取间距刻度里最小的一档。码的大小跟着内容长短走,大约 150–180 点见方
    private static let modulePoints = DesignTokens.Spacing.xs
    /// 四周留几个模块的静区(二维码规范的建议值;不留白手机认不出)
    private static let quietModules = 4

    /// 给页面用的入口:按主屏的倍率出图
    @MainActor
    static func makeForScreen(_ payload: String) -> NSImage? {
        make(payload, scale: NSScreen.main?.backingScaleFactor ?? 2)
    }

    /// `scale` 是屏幕的倍率(每个模块 = 点数 × 倍率 个像素)。返回的图按点给大小,页面照原尺寸放。
    /// 出不了码是 nil
    static func make(_ payload: String, scale: CGFloat) -> NSImage? {
        guard let code = QrCode.image(for: payload) else { return nil }
        let modules = Int(code.extent.width)  // 原码每个模块 1 像素,正方形
        guard modules > 0, let raw = CIContext().createCGImage(code, from: code.extent) else { return nil }
        let pixelsPerModule = max(1, Int((modulePoints * scale).rounded()))
        let quiet = quietModules * pixelsPerModule
        let side = modules * pixelsPerModule + quiet * 2
        guard
            let canvas = CGContext(
                data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return nil }
        // 白底不是界面的白阶:二维码要求浅色的静区,手机才认得出
        canvas.setFillColor(NSColor.white.cgColor)
        canvas.fill(CGRect(x: 0, y: 0, width: side, height: side))
        canvas.interpolationQuality = .none  // 最近邻放大,模块的边不糊
        canvas.draw(
            raw,
            in: CGRect(
                x: quiet, y: quiet, width: modules * pixelsPerModule, height: modules * pixelsPerModule))
        guard let image = canvas.makeImage() else { return nil }
        let points = CGFloat(side) / scale
        return NSImage(cgImage: image, size: NSSize(width: points, height: points))
    }
}
