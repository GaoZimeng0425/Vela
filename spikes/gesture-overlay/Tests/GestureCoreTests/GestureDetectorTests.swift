import Foundation
import Testing
@testable import GestureCore

@Suite struct GestureDetectorTests {

    /// 合成顺时针圆(带轻微噪声),应命中 circle 且几何接近
    @Test func detectsCircle() {
        var d = GestureDetector()
        var t = 0.0
        let cx = 400.0, cy = 300.0, r = 90.0
        var hit: Gesture?
        // 一整圈 + 少许过冲(过冲让当前点回到早先点容差内)
        for i in 0...95 {
            let a = Double(i) / 95 * 2 * .pi * 1.05
            let jitterX = Double(i % 3) * 0.4
            hit = d.feed(x: cx + cos(a) * r + jitterX, y: cy + sin(a) * r, t: t)
            t += 12
            if hit != nil { break }
        }
        guard let g = hit else {
            Issue.record("整圈未命中 circle"); return
        }
        #expect(g.kind == .circle)
        #expect(abs(g.width - 2 * r) < 20)
        #expect(abs(g.height - 2 * r) < 20)
    }

    /// 直线移动不应命中任何手势
    @Test func straightLineIsSilence() {
        var d = GestureDetector()
        var t = 0.0
        var any: Gesture?
        for i in 0..<200 {
            any = d.feed(x: Double(i) * 4, y: 300, t: t) ?? any
            t += 12
        }
        #expect(any == nil)
    }

    /// 快速反复涂抹(小区域多次急转)应命中 scribble
    @Test func detectsScribble() {
        var d = GestureDetector()
        var t = 0.0
        var hit: Gesture?
        // 8 个来回,横向 60px,速度快(急转 ≥ 2.1rad)
        for i in 0..<400 {
            let x = 300.0 + Double(i % 30) * 2
            let y = 300.0 + Double((i / 30) % 2) * 25
            hit = d.feed(x: x, y: y, t: t) ?? hit
            t += 5
        }
        guard let g = hit else {
            Issue.record("涂抹未命中 scribble"); return
        }
        #expect(g.kind == .scribble)
    }

    /// 冷却期内喂点应清缓冲不触发
    @Test func cooldownBlocksImmediateRetrigger() {
        var d = GestureDetector()
        var t = 0.0
        var hits = 0
        for i in 0...250 {
            let a = Double(i) / 250 * 2 * .pi * 2.5  // 2.5 圈;步距 ~5px(高于 3px 抽稀)
            if d.feed(x: 400 + cos(a) * 80, y: 300 + sin(a) * 80, t: t) != nil {
                hits += 1
            }
            t += 15
        }
        #expect(hits == 2)  // 第二圈应再次命中,但 2.5 圈不够第三次
    }
}
