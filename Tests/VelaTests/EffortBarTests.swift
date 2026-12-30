import AppKit
import SwiftUI
import Testing
@testable import Vela

/// 思考强度的条(DESIGN.md「思考强度的条」):位置与档位的换算,画出来的颜色
@MainActor
@Suite("思考强度的条", .timeLimit(.minutes(1)))
struct EffortBarTests {
    @Test("几档各占两头与正中,中间均分;位置离哪档最近就是哪档,两头夹住")
    func positionsAndNearest() {
        #expect(EffortBar.position(of: 0, count: 3) == 0)
        #expect(EffortBar.position(of: 1, count: 3) == 0.5)
        #expect(EffortBar.position(of: 2, count: 3) == 1)
        // 分界在两档的正中:0.25 以里是低,0.75 以外是最大
        #expect(EffortBar.nearest(to: 0.2, count: 3) == 0)
        #expect(EffortBar.nearest(to: 0.3, count: 3) == 1)
        #expect(EffortBar.nearest(to: 0.74, count: 3) == 1)
        #expect(EffortBar.nearest(to: 0.8, count: 3) == 2)
        #expect(EffortBar.nearest(to: -1, count: 3) == 0)
        #expect(EffortBar.nearest(to: 2, count: 3) == 2)
        #expect(EffortBar.nearest(to: 0.7, count: 1) == 0)
        #expect(EffortBar.position(of: 3, count: 1) == 0)
    }

    @Test("手指落点换位置:两头各扣半个圆钮(圆钮整个走在槽里),越界夹住")
    func fractionFromPoint() {
        let half = EffortBar.Metrics.thumb / 2
        #expect(EffortBar.fraction(at: half, width: 280) == 0)
        #expect(EffortBar.fraction(at: 280 - half, width: 280) == 1)
        #expect(abs(EffortBar.fraction(at: 140, width: 280) - 0.5) < 1e-9)
        #expect(EffortBar.fraction(at: -5, width: 280) == 0)
        #expect(EffortBar.fraction(at: 999, width: 280) == 1)
        #expect(EffortBar.fraction(at: 10, width: 0) == 0)
    }

    /// 离屏出图:条垫在一块已知的深色平色底上(玻璃离屏画不出);点用条自己的坐标,y 从条顶往下
    private func render(current: String) throws -> NSBitmapImageRep {
        let view = ZStack {
            Rectangle().fill(Color(white: 0.16))
            EffortBar(levels: ["low", "high", "max"], current: current) { _ in }
        }
        .frame(width: 280, height: EffortBar.Metrics.thumb)
        .environment(\.colorScheme, .dark)
        let renderer = ImageRenderer(content: view)
        renderer.scale = 1
        let image = try #require(renderer.nsImage)
        return try #require(image.tiffRepresentation.flatMap { NSBitmapImageRep(data: $0) })
    }

    private func channels(_ rep: NSBitmapImageRep, x: Int, y: Int) throws -> (r: Double, g: Double, b: Double) {
        let color = try #require(rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        color.getRed(&r, green: &g, blue: &b, alpha: &a)
        return (Double(r) * 255, Double(g) * 255, Double(b) * 255)
    }

    @Test("像素:槽是一层填充、填到圆钮那一段更实,圆钮在当前档上、是白的;槽比整条矮,上下各露一点底")
    func rendersFillAndThumb() throws {
        let low = try render(current: "low"), high = try render(current: "high")
        let background = try channels(low, x: 140, y: 0)
        // 槽高 24 在 28 里居中:最上面一行还是底
        #expect(background.r < 60 && background.g < 60 && background.b < 60, "\(background)")
        func gap(_ a: (r: Double, g: Double, b: Double), _ b: (r: Double, g: Double, b: Double)) -> Double {
            let dr = a.r - b.r, dg = a.g - b.g, db = a.b - b.b
            return (dr * dr + dg * dg + db * db).squareRoot()
        }
        // 高那一档:圆钮在正中,左(40)是填实的一段,右(240)是没填的槽;填实的比没填的离底更远
        let filled = try channels(high, x: 40, y: 14), unfilled = try channels(high, x: 240, y: 14)
        #expect(gap(filled, background) > gap(unfilled, background) + 3, "填实的 \(filled),没填的 \(unfilled),底 \(background)")

        // 圆钮:低在左头,高在正中;都是白的
        let leftThumb = try channels(low, x: 14, y: 14), middleThumb = try channels(high, x: 140, y: 14)
        for thumb in [leftThumb, middleThumb] {
            #expect(thumb.r > 245 && thumb.g > 245 && thumb.b > 245, "圆钮 \(thumb)")
        }
    }
}
