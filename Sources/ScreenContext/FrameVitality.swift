import CoreGraphics
import Foundation

/// 票 C1(黑帧/纯色帧检测):设计目标是整幅同色的假帧——黑帧/无信号/管线抖动/显示器
/// 切换瞬间,喂给视觉模型 = 看不到东西或给出垃圾坐标。采样若干像素,极差低于阈值 =
/// 无有效画面,按采集失败处理(返回 nil,大脑降级)。注意:macOS 锁屏常是模糊壁纸+时钟
/// (非纯色),可能放行——真机形态待核;放行时由视觉模型「看不清就直说」兜底,不算失效。
enum FrameVitality {
    /// 采样网格边长(16×16 = 256 个采样点,足够代表性且开销恒定)
    private static let sampleSize = 16
    /// 全部采样点的通道极差低于此值(0-255)视为纯色帧;留 8 的容差吸收 JPEG 前的压缩噪声
    private static let uniformTolerance: UInt8 = 8

    /// 帧是否「无有效画面」(纯黑是纯色的特例)。
    static func isUniformFrame(_ image: CGImage) -> Bool {
        guard let context = CGContext(
            data: nil, width: sampleSize, height: sampleSize,  // CG 自管缓冲(评审 P2-2:
            bitsPerComponent: 8, bytesPerRow: sampleSize,      // 数组指针喂 data 是形式 UB)
            space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else { return false }  // 缩不出来 ≠ 无效帧:宁可放行交给视觉模型判「看不清」
        context.interpolationQuality = .low
        context.draw(image, in: CGRect(x: 0, y: 0, width: sampleSize, height: sampleSize))
        guard let base = context.data else { return false }
        let buffer = UnsafeBufferPointer(
            start: base.assumingMemoryBound(to: UInt8.self), count: sampleSize * sampleSize)

        // 灰度极差:同色(含全黑/全白)→ 极差 < 容差
        guard let darkest = buffer.min(), let brightest = buffer.max() else { return false }
        return brightest - darkest < uniformTolerance
    }
}
