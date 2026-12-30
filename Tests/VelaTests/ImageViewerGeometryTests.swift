import Foundation
import Testing
@testable import Vela

/// 看大图的几何(纯函数)
@Suite("看大图的几何", .timeLimit(.minutes(5)))
struct ImageViewerGeometryTests {
    private let viewport = CGSize(width: 1000, height: 800)
    private var wide: ImageStage { ImageStage(image: CGSize(width: 2000, height: 1000), viewport: viewport) }
    private var tall: ImageStage { ImageStage(image: CGSize(width: 500, height: 1000), viewport: viewport) }

    @Test("适合窗口:整张图放得下并居中")
    func fit() {
        #expect(wide.frame(for: .fit) == CGRect(x: 0, y: 150, width: 1000, height: 500))
        #expect(tall.frame(for: .fit) == CGRect(x: 300, y: 0, width: 400, height: 800))
    }

    @Test("双击放大至少铺满窗口且不小于 2 倍;细长图不被 6 倍上限卡住")
    func fill() {
        #expect(tall.fillScale == 2.5)
        #expect(wide.fillScale == 2)
        let strip = ImageStage(image: CGSize(width: 100, height: 4000), viewport: viewport)
        let filled = strip.zoom(.fit, to: strip.fillScale, around: CGPoint(x: 500, y: 400))
        #expect(abs(strip.frame(for: filled).width - 1000) < 0.001)
    }

    @Test("缩放时指针底下那一点不动;夹在适合窗口与 6 倍之间")
    func zoom() {
        let zoomed = wide.zoom(.fit, to: 4, around: CGPoint(x: 250, y: 400))
        let frame = wide.frame(for: zoomed)
        #expect(frame.size == CGSize(width: 4000, height: 2000))
        #expect(abs((250 - frame.minX) / frame.width - 0.25) < 0.0001)
        let center = CGPoint(x: 500, y: 400)
        #expect(wide.zoom(.fit, to: 40, around: center).scale == 6)
        #expect(wide.zoom(wide.zoom(.fit, to: 3, around: .zero), to: 0.4, around: center) == .fit)
    }

    @Test("平移拖不出图的边界,放得下的那个方向居中不动")
    func pan() {
        let frame = wide.frame(for: wide.pan(ImageZoom(scale: 2, offset: .zero), by: CGSize(width: 9999, height: -9999)))
        #expect(frame.minX == 0 && frame.maxY == 800)
        let panned = wide.pan(ImageZoom(scale: 1.2, offset: .zero), by: CGSize(width: 30, height: 80))
        #expect(panned.offset == CGSize(width: 30, height: 0))
    }

    @Test("裁过的方框里:图保持比例填满,只是露出的范围不同")
    func coveringKeepsRatio() {
        for box in [CGSize(width: 52, height: 52), CGSize(width: 44, height: 140), CGSize(width: 180, height: 44)] {
            let drawn = wide.covering(box)
            #expect(abs(drawn.width / drawn.height - 2) < 0.0001, "\(box)")
            #expect(drawn.width >= box.width - 0.0001 && drawn.height >= box.height - 0.0001, "\(box)")
            #expect(abs(drawn.width - box.width) < 0.0001 || abs(drawn.height - box.height) < 0.0001, "\(box)")
        }
    }

    @Test("窗口坐标翻成左上角原点")
    func flip() {
        let flipped = ImageStage.viewportFrame(fromWindow: CGRect(x: 10, y: 20, width: 30, height: 40),
                                               viewport: CGSize(width: 100, height: 200))
        #expect(flipped == CGRect(x: 10, y: 140, width: 30, height: 40))
    }

    @Test("一次横扫最多翻一张,竖着滚不翻")
    func swipe() {
        var swipe = PageSwipe()
        #expect(swipe.move(by: CGSize(width: -30, height: 0)) == 0)
        #expect(swipe.move(by: CGSize(width: -40, height: 0)) == 1)
        #expect(swipe.move(by: CGSize(width: -400, height: 0)) == 0)
        var back = PageSwipe()
        #expect(back.move(by: CGSize(width: 90, height: 5)) == -1)
        var vertical = PageSwipe()
        #expect(vertical.move(by: CGSize(width: 70, height: 200)) == 0)
    }
}
