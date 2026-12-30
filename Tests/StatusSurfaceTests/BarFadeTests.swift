import AppKit
import StatusSurface
import SwiftUI
import Testing
import TestWaits

/// 条底下的过渡:内容往上滚进条里时一路变淡、同时糊开;停在最上面时不碰到过渡。
/// 量的是离屏画出来的亮度:黑底上铺一整片白的内容,某一行有多亮就是内容在那儿剩几成。
/// 糊开由系统合成,离屏画不出来,这里只认它铺在哪一段;糊成什么样看上屏留影(BarFadeSnapshotTests)
@MainActor
@Suite("条底下的过渡", .timeLimit(.minutes(5)))
struct BarFadeTests {
    /// 条高 66(对话窗口的顶栏),过渡再往下伸 24:一共 90
    private let barHeight: CGFloat = 66

    @Test("滚进条底下:自下而上只减不增,标题那一行还剩两三成,到窗口顶没了,过渡以下是完整的")
    func contentFadesUnderBar() async throws {
        let window = makeWindow()
        defer { window.close() }
        try await scroll(window, to: 1000)
        let left = try brightness(in: window, rows: Array(stride(from: 1, through: 99, by: 2)))
        #expect(left.first! < 0.05, "\(left)")
        #expect((0.15...0.35).contains(left[13]), "标题那一行(27 点):\(left[13])")
        #expect((0.5...0.75).contains(left[32]), "条的下沿(65 点):\(left[32])")
        #expect(left.last! > 0.98, "\(left)")
        #expect(zip(left, left.dropFirst()).allSatisfy { $0 <= $1 + 0.01 }, "\(left)")
        // 没有一行字(约 16 点)的高度里就从看得清到没了的地方
        #expect(zip(left, left.dropFirst(8)).allSatisfy { $1 - $0 < 0.35 }, "\(left)")
    }

    @Test("停在最上面:内容从过渡的末尾开始,第一行是完整的,条底下是空的")
    func restingContentIsUntouched() async throws {
        let window = makeWindow()
        defer { window.close() }
        try await scroll(window, to: nil)
        let left = try brightness(in: window, rows: [10, 40, 70, 88, 92, 100])
        #expect(left[0...3].allSatisfy { $0 < 0.02 }, "\(left)")
        #expect(left[4...5].allSatisfy { $0 > 0.98 }, "\(left)")
    }

    @Test("糊开的那一条正好铺在过渡那一段;窗口改了大小跟着铺满,不多出一条")
    func blurCoversTheFade() async throws {
        let window = makeWindow()
        defer { window.close() }
        #expect(await TestWaits.untilOnMain { blurs(in: window) == [CGRect(x: 0, y: 0, width: 440, height: 90)] }, "\(blurs(in: window))")
        window.setContentSize(NSSize(width: 520, height: 400))
        #expect(await TestWaits.untilOnMain { blurs(in: window) == [CGRect(x: 0, y: 0, width: 520, height: 90)] }, "\(blurs(in: window))")
    }

    @Test("浮在上面的卡片伸进这一段,卡里自己的滚动区不跟着糊")
    func floatingCardStaysSharp() async throws {
        // 离窗口顶 12、几乎一样宽:对话窗口里长到顶的审批卡、小窗口里的命令弹窗
        let window = makeWindow(card: ScrollView { Color.gray.frame(height: 900) }.padding(12))
        defer { window.close() }
        #expect(await TestWaits.untilOnMain { !blurs(in: window).isEmpty })
        window.setContentSize(NSSize(width: 520, height: 400)) // 再摆一次:卡片这时一定已经在窗口里了
        #expect(await TestWaits.untilOnMain { blurs(in: window) == [CGRect(x: 0, y: 0, width: 520, height: 90)] }, "\(blurs(in: window))")
    }

    /// 条里的字按 1 倍分辨率重画,比外面的虚:下沿要是硬边,压在那儿的一行字会上半截虚、下半截清楚。
    /// 糊开离屏画不出来,给条涂上白看它自己从哪儿到哪儿、多实;真截图上有没有缝见 BarFadeSnapshotTests
    @Test("糊开的那一条没有硬边:越往下越透,到下沿正好透明")
    func blurHasNoHardEdge() async throws {
        let window = makeWindow()
        defer { window.close() }
        #expect(await TestWaits.untilOnMain { !blurStrips(in: window).isEmpty })
        let strip = try #require(blurStrips(in: window).first)
        strip.backgroundFilters = []
        strip.layer?.backgroundColor = .white
        let solid = try opacity(of: strip)
        #expect(solid.count == 90)
        #expect(solid.prefix(40).allSatisfy { $0 > 0.98 }, "标题那一行要糊透:\(solid)")
        #expect(solid.last! < 0.05, "\(solid)")
        #expect(zip(solid, solid.dropFirst()).allSatisfy { $0 >= $1 - 0.01 && $0 - $1 < 0.06 }, "\(solid)")
    }

    // MARK: - 道具

    private func makeWindow(card: some View = EmptyView()) -> NSWindow {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 440, height: 580), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: ScrollView {
            Color.white.frame(height: 3000)
        }
        .scrollIndicators(.never)
        .modifier(BarFade())
        .safeAreaInset(edge: .top, spacing: 0) { Color.clear.frame(height: barHeight) }
        .background(.black)
        .overlay { card })
        window.contentView?.layoutSubtreeIfNeeded()
        return window
    }

    private struct NoList: Error {}

    private func list(in window: NSWindow) throws -> NSScrollView {
        func find(_ view: NSView) -> NSScrollView? { view as? NSScrollView ?? view.subviews.lazy.compactMap(find).first }
        guard let list = window.contentView.flatMap(find) else { throw NoList() }
        return list
    }

    /// 滚到 `offset`(不给就停在最上面),等位置落定
    private func scroll(_ window: NSWindow, to offset: CGFloat?) async throws {
        let list = try list(in: window)
        guard let offset else { return }
        #expect(await TestWaits.untilOnMain {
            list.contentView.scroll(to: NSPoint(x: 0, y: offset))
            list.reflectScrolledClipView(list.contentView)
            return list.contentView.bounds.minY == offset
        })
    }

    /// 窗口正中那一列,这几行(离窗口顶多少点)的亮度,0 到 1
    private func brightness(in window: NSWindow, rows: [Int]) throws -> [Double] {
        let view = try #require(window.contentView)
        view.layoutSubtreeIfNeeded()
        let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: image)
        let scale = CGFloat(image.pixelsWide) / view.bounds.width
        return try rows.map { row in
            // 只有黑白两色,读一个通道就够;不转灰度色彩空间,那一步会改数
            try Double(#require(image.colorAt(x: image.pixelsWide / 2, y: Int(CGFloat(row) * scale))).redComponent)
        }
    }

    /// 只画这一条自己(不带外层的变淡),自上而下每一点高的地方有多实,0 到 1
    private func opacity(of strip: NSView) throws -> [Double] {
        let image = try #require(strip.bitmapImageRepForCachingDisplay(in: strip.bounds))
        strip.cacheDisplay(in: strip.bounds, to: image)
        let scale = CGFloat(image.pixelsHigh) / strip.bounds.height
        return try (0..<Int(strip.bounds.height)).map { row in
            try Double(#require(image.colorAt(x: image.pixelsWide / 2, y: Int(CGFloat(row) * scale))).alphaComponent)
        }
    }

    /// 窗口里带背景滤镜的那几条在哪(原点在左上角)
    private func blurs(in window: NSWindow) -> [CGRect] {
        guard let root = window.contentView else { return [] }
        return blurStrips(in: window).map { strip in
            let frame = strip.convert(strip.bounds, to: nil)
            return CGRect(x: frame.minX, y: root.bounds.height - frame.maxY, width: frame.width, height: frame.height)
        }
    }

    private func blurStrips(in window: NSWindow) -> [NSView] {
        func find(_ view: NSView) -> [NSView] { (view.backgroundFilters.isEmpty ? [] : [view]) + view.subviews.flatMap(find) }
        return window.contentView.map(find) ?? []
    }
}
