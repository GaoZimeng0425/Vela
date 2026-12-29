import CoreGraphics
import Testing
@testable import ScreenContext

/// 圈选(ADR-0019 第 4 条;2026-12-29 第三轮真机反馈起只取图):环的重心与外接矩形——不碰 AX 的纯几何
@Suite("Lasso", .timeLimit(.minutes(1)))
struct LassoTests {
    private func square(_ x: CGFloat, _ y: CGFloat, _ side: CGFloat) -> [CGPoint] {
        [CGPoint(x: x, y: y), CGPoint(x: x + side, y: y), CGPoint(x: x + side, y: y + side), CGPoint(x: x, y: y + side)]
    }

    @Test("重心是各点的平均;没有点是 nil")
    func centroid() {
        #expect(LassoSampling.centroid(of: []) == nil)
        #expect(LassoSampling.centroid(of: square(0, 0, 10)) == CGPoint(x: 5, y: 5))
        #expect(LassoSampling.centroid(of: [CGPoint(x: 1, y: 2), CGPoint(x: 3, y: 4)]) == CGPoint(x: 2, y: 3))
    }

    @Test("外接矩形:各点的包围盒;首尾重复的点不算;没有点是 nil")
    func boundingRect() {
        #expect(LassoSampling.boundingRect(of: square(10, 20, 100)) == CGRect(x: 10, y: 20, width: 100, height: 100))
        // 起收笔落在同一处:重复点不改包围盒
        #expect(LassoSampling.boundingRect(of: square(10, 20, 100) + [CGPoint(x: 10, y: 20)])
            == CGRect(x: 10, y: 20, width: 100, height: 100))
        #expect(LassoSampling.boundingRect(of: []) == nil)
        #expect(LassoSampling.boundingRect(of: [CGPoint(x: 7, y: 9)]) == CGRect(x: 7, y: 9, width: 0, height: 0))
    }

    @Test("取图的范围:够大就是外接矩形;太小的圈以重心为中心撑到最小见方")
    func cropRectMinimumSize() {
        // 够大:原样
        #expect(LassoSampling.cropRect(of: square(10, 20, 300)) == CGRect(x: 10, y: 20, width: 300, height: 300))
        // 宽够、高不够:一样撑(两边都到最小)
        let small = square(100, 100, 10) // 10×10,重心 (105,105)
        #expect(LassoSampling.cropRect(of: small) == CGRect(x: 105 - 32, y: 105 - 32, width: 64, height: 64))
        // 最小尺寸可换
        #expect(LassoSampling.cropRect(of: small, minimum: 20) == CGRect(x: 105 - 10, y: 105 - 10, width: 20, height: 20))
        // 已经有最小见方的圈不再撑
        #expect(LassoSampling.cropRect(of: square(100, 100, 20), minimum: 20) == CGRect(x: 100, y: 100, width: 20, height: 20))
        #expect(LassoSampling.cropRect(of: [], minimum: 64) == nil)
    }
}
