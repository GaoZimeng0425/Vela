import AppKit
import SwiftUI
import Testing
import TestWaits
@testable import StatusSurface

/// 滚动区的边缘(DESIGN.md「滚动区的边缘」):哪边还有没露出来的,哪边才渐隐,长度跟着离边缘的距离走
@MainActor
@Suite("滚动区的边缘", .timeLimit(.minutes(5)))
struct ScrollFadeTests {
    private let length = ScrollFade.length

    private func amounts(offset: CGFloat, content: CGFloat, container: CGFloat = 200,
                         insets: EdgeInsets = EdgeInsets()) -> ScrollFadeAmounts {
        ScrollFadeAmounts(offset: CGPoint(x: 0, y: offset), content: CGSize(width: 100, height: content),
                          container: CGSize(width: 100, height: container), insets: insets, length: length)
    }

    @Test("放得下:两边都没有;回弹着也没有多出来的一边")
    func fits() {
        #expect(amounts(offset: 0, content: 150) == ScrollFadeAmounts())
        #expect(amounts(offset: 0, content: 200) == ScrollFadeAmounts())
        #expect(amounts(offset: 0.3, content: 200.3) == ScrollFadeAmounts()) // 零头不算
    }

    @Test("在头只有下边,在中间两边都满,在尾只有上边")
    func headMiddleTail() {
        #expect(amounts(offset: 0, content: 1000) == ScrollFadeAmounts(bottom: length))
        #expect(amounts(offset: 400, content: 1000) == ScrollFadeAmounts(top: length, bottom: length))
        #expect(amounts(offset: 800, content: 1000) == ScrollFadeAmounts(top: length))
    }

    @Test("长度随离边缘的距离长出来;回弹越界不出负数、不超长")
    func growsAndClamps() {
        #expect(amounts(offset: 5, content: 1000).top == 5)
        #expect(amounts(offset: 795, content: 1000).bottom == 5)
        #expect(amounts(offset: -40, content: 1000) == ScrollFadeAmounts(bottom: length))
        #expect(amounts(offset: 860, content: 1000) == ScrollFadeAmounts(top: length))
    }

    @Test("内容长高、缩短,量跟着变")
    func contentResizes() {
        #expect(amounts(offset: 0, content: 180).bottom == 0)
        #expect(amounts(offset: 0, content: 210).bottom == 10)
    }

    /// 实测的 ScrollGeometry:containerSize 是扣掉内缩后看得清的那一块,offset 从 -insets.top 走到 content - container - insets.top
    @Test("有内缩:停在头、停在尾都只有另一边;放得下时两边都没有", arguments: [(52.0, 0.0), (0.0, 40.0), (52.0, 40.0)])
    func insets(top: CGFloat, bottom: CGFloat) {
        let insets = EdgeInsets(top: top, leading: 0, bottom: bottom, trailing: 0)
        let container = 200 - top - bottom
        #expect(amounts(offset: -top, content: 1000, container: container, insets: insets) == ScrollFadeAmounts(bottom: length))
        #expect(amounts(offset: 1000 - container - top, content: 1000, container: container, insets: insets)
            == ScrollFadeAmounts(top: length))
        #expect(amounts(offset: -top, content: container - 1, container: container, insets: insets) == ScrollFadeAmounts())
        let sideways = ScrollFadeAmounts(offset: CGPoint(x: 1000 - container - top, y: 0), content: CGSize(width: 1000, height: 40),
                                         container: CGSize(width: container, height: 40),
                                         insets: EdgeInsets(top: 0, leading: top, bottom: 0, trailing: bottom), length: length)
        #expect(sideways == ScrollFadeAmounts(leading: length))
    }

    /// 同一个视图套与不套渐隐各画一张,滚到 `end`,返回最下面 `band` 点里正中一列两张图各有多亮
    private func bottomBand(_ view: some View, faded: some View, toEnd: Bool, band: Int = 30) async throws -> ([Double], [Double]) {
        func draw(_ root: some View) async throws -> [Double] {
            _ = NSApplication.shared
            let host = NSHostingView(rootView: root.environment(\.colorScheme, .light))
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 240),
                                  styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.titlebarAppearsTransparent = true
            window.contentView = host
            window.setContentSize(NSSize(width: 200, height: 240))
            defer { window.close() }
            host.layoutSubtreeIfNeeded()
            let scroll = try #require(Self.scrollView(in: host))
            #expect(await TestWaits.untilOnMain { (scroll.documentView?.frame.height ?? 0) > 500 })
            let clip = scroll.contentView
            let target = NSRect(origin: NSPoint(x: 0, y: toEnd ? 100_000 : -100_000), size: clip.bounds.size)
            clip.scroll(to: clip.constrainBoundsRect(target).origin)
            scroll.reflectScrolledClipView(clip)
            try await Task.sleep(for: .milliseconds(300)) // 遮罩在下一拍跟上,没有信号可等
            host.layoutSubtreeIfNeeded()
            let image = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: image)
            let scale = CGFloat(image.pixelsHigh) / host.bounds.height
            return (240 - band..<240).map { row in
                Double(image.colorAt(x: image.pixelsWide / 2, y: Int(CGFloat(row) * scale))?.alphaComponent ?? 0)
            }
        }
        return try await (draw(view), draw(faded))
    }

    @Test("画出来:有安全区内缩的滚动区滚到底,末行是完整的")
    func insetEndIsWhole() async throws {
        let list = ScrollView { Color.black.frame(height: 800) }.scrollIndicators(.never)
        let (plain, faded) = try await bottomBand(list.safeAreaPadding(.top, 52),
                                                  faded: list.scrollFade().safeAreaPadding(.top, 52), toEnd: true)
        #expect(plain.allSatisfy { $0 > 0.95 }, "\(plain)")
        #expect(faded == plain, "\(faded)")
        // 停在头两张得不一样:不然是几何没送到、渐隐根本没起作用,上面那条相等就说明不了什么
        let head = try await bottomBand(list.safeAreaPadding(.top, 52),
                                        faded: list.scrollFade().safeAreaPadding(.top, 52), toEnd: false)
        #expect(head.1 != head.0, "\(head)")
    }

    @Test("画出来:照设置页的写法(表单 + 条底下的过渡),滚到底与不套渐隐一样,停在头下边是淡的")
    func settingsFormEndIsWhole() async throws {
        let form = Form {
            ForEach(0..<30) { _ in Color.black.frame(height: 24) }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        // 表单末节下面系统另留约 30pt 的空,比渐隐还高:用负的边距抵掉,末行贴到底,渐隐盖没盖到它才看得出来
        .contentMargins(.bottom, -30, for: .scrollContent)
        .scrollIndicators(.never)
        let plain = form.modifier(BarFade())
        let faded = form.scrollFade(.bottom).modifier(BarFade())
        let end = try await bottomBand(plain, faded: faded, toEnd: true, band: 60)
        #expect((end.0.suffix(8).max() ?? 0) > 0.9, "末行没贴到底:\(end.0)")
        #expect(end.1 == end.0, "\(end)")
        let head = try await bottomBand(plain, faded: faded, toEnd: false)
        #expect(head.1 != head.0, "停在头还有没露出来的,下边该是淡的")
    }

    @Test("横向同一套;地方太矮时每边最多占三分之一")
    func horizontalAndShort() {
        let wide = ScrollFadeAmounts(offset: CGPoint(x: 10, y: 0), content: CGSize(width: 500, height: 40),
                                     container: CGSize(width: 200, height: 40), insets: EdgeInsets(), length: length)
        #expect(wide == ScrollFadeAmounts(leading: 10, trailing: length))
        #expect(amounts(offset: 100, content: 1000, container: 30) == ScrollFadeAmounts(top: 10, bottom: 10))
        #expect(wide.only(.leading) == ScrollFadeAmounts(leading: 10))
    }

    // MARK: - 离屏画出来看

    /// 一列纯黑的内容放进白底的滚动区,量窗口正中一列各行有多黑(1 是完整,0 是没了)
    private func ink(offset: CGFloat, content: CGFloat, rows: [Int]) async throws -> [Double] {
        _ = NSApplication.shared
        let host = NSHostingView(rootView: ScrollView { Color.black.frame(height: content) }
            .scrollIndicators(.never).scrollFade().background(Color.white).frame(width: 100, height: 200)
            .environment(\.colorScheme, .light))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 200), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        let scroll = try #require(Self.scrollView(in: host))
        scroll.contentView.scroll(to: NSPoint(x: 0, y: offset))
        scroll.reflectScrolledClipView(scroll.contentView)
        var found: [Double] = []
        _ = await TestWaits.untilOnMain {
            host.layoutSubtreeIfNeeded()
            guard let image = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return false }
            host.cacheDisplay(in: host.bounds, to: image)
            let scale = CGFloat(image.pixelsHigh) / host.bounds.height
            found = rows.map { 1 - Double(image.colorAt(x: image.pixelsWide / 2, y: Int(CGFloat($0) * scale))?.redComponent ?? 1) }
            return found.contains { $0 > 0.9 }
        }
        return found
    }

    static func scrollView(in view: NSView) -> NSScrollView? {
        if let scroll = view as? NSScrollView { return scroll }
        return view.subviews.lazy.compactMap(scrollView(in:)).first
    }

    @Test("画出来:被截断的那边一路变淡,滚到头的那边是完整的")
    func rendersFade() async throws {
        let rows = [1, 12, 100, 188, 198]
        let middle = try await ink(offset: 300, content: 800, rows: rows)
        #expect(middle[0] < 0.2 && middle[4] < 0.2, "\(middle)")
        #expect((0.3...0.7).contains(middle[1]) && (0.3...0.7).contains(middle[3]), "\(middle)")
        #expect(middle[2] > 0.95, "\(middle)")
        let top = try await ink(offset: 0, content: 800, rows: rows)
        #expect(top[0] > 0.95 && top[4] < 0.2, "\(top)")
        let end = try await ink(offset: 600, content: 800, rows: rows)
        #expect(end[0] < 0.2 && end[4] > 0.95, "\(end)")
    }

    @Test("套在一起(外层横向、里面每列竖向):各遮各的方向")
    func nested() async throws {
        _ = NSApplication.shared
        let host = NSHostingView(rootView: ScrollView(.horizontal) {
            HStack(spacing: 0) {
                ForEach(0..<4) { _ in
                    ScrollView { Color.black.frame(width: 100, height: 800) }.scrollIndicators(.never).scrollFade()
                }
            }
        }.scrollIndicators(.never).scrollFade(.horizontal).background(Color.white).frame(width: 200, height: 200)
            .environment(\.colorScheme, .light))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 200), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        var found: [Double] = []
        // 停在左上:右边与下边还有,左边与上边到头
        let points = [(2, 100), (100, 100), (197, 100), (50, 2), (50, 197)]
        _ = await TestWaits.untilOnMain {
            host.layoutSubtreeIfNeeded()
            guard let image = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return false }
            host.cacheDisplay(in: host.bounds, to: image)
            let scale = CGFloat(image.pixelsHigh) / host.bounds.height
            found = points.map { x, y in
                1 - Double(image.colorAt(x: Int(CGFloat(x) * scale), y: Int(CGFloat(y) * scale))?.redComponent ?? 1)
            }
            return found[1] > 0.9 && found[2] < 0.3 && found[4] < 0.3
        }
        #expect(found[0] > 0.9 && found[1] > 0.9 && found[3] > 0.9, "\(found)")
        #expect(found[2] < 0.3 && found[4] < 0.3, "\(found)")
    }

    @Test("挨着标题栏的滚动区会往外多伸一截:渐隐仍从看得见的那条边起")
    func underTitleBar() async throws {
        _ = NSApplication.shared
        let host = NSHostingView(rootView: VStack(spacing: 0) {
            ScrollView { Color.black.frame(height: 800) }.scrollIndicators(.never).scrollFade()
                .frame(width: 100, height: 200).clipped().padding(.top, 12)
            Spacer(minLength: 0)
        }.frame(width: 100, height: 240).background(Color.white).ignoresSafeArea().environment(\.colorScheme, .light))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 240),
                              styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.titlebarAppearsTransparent = true
        window.contentView = host
        window.setContentSize(NSSize(width: 100, height: 240))
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        let scroll = try #require(Self.scrollView(in: host))
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 300))
        scroll.reflectScrolledClipView(scroll.contentView)
        var found: [Double] = []
        _ = await TestWaits.untilOnMain {
            host.layoutSubtreeIfNeeded()
            guard let image = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return false }
            host.cacheDisplay(in: host.bounds, to: image)
            let scale = CGFloat(image.pixelsHigh) / host.bounds.height
            found = [13, 24, 100].map { 1 - Double(image.colorAt(x: image.pixelsWide / 2, y: Int(CGFloat($0) * scale))?.redComponent ?? 1) }
            return found[2] > 0.9 && found[0] < 0.2
        }
        #expect(found[0] < 0.2 && (0.3...0.7).contains(found[1]) && found[2] > 0.9, "\(found)")
    }

    // MARK: - 程序滚过去的那一行

    @Test("scrollTo 到渐隐记号上:那一行离两边都不小于渐隐的长度,滚到头时贴着头")
    func scrollTargetClearsFade() async throws {
        final class Box { var proxy: ScrollViewProxy?; var frames: [Int: CGRect] = [:] }
        let box = Box()
        _ = NSApplication.shared
        let host = NSHostingView(rootView: ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(0..<30) { index in
                        Text("行 \(index)").frame(height: 30).frame(maxWidth: .infinity)
                            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("list")) } action: { box.frames[index] = $0 }
                            .scrollFadeTarget(index)
                    }
                }
            }
            .scrollFade()
            .coordinateSpace(.named("list"))
            .onAppear { box.proxy = proxy }
        }.frame(width: 100, height: 200))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 200), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        #expect(await TestWaits.untilOnMain { box.proxy != nil && box.frames[29] != nil })
        let proxy = try #require(box.proxy)

        func reach(_ index: Int, _ ok: @escaping (CGRect) -> Bool) async {
            proxy.scrollTo(ScrollFadeTarget(index))
            let done = await TestWaits.untilOnMain {
                host.layoutSubtreeIfNeeded()
                return box.frames[index].map(ok) == true
            }
            #expect(done, "第 \(index) 行停在 \(String(describing: box.frames[index]))")
        }
        await reach(12) { abs($0.maxY - (200 - ScrollFade.length)) <= 1 }
        await reach(8) { $0.minY >= ScrollFade.length - 1 && $0.maxY <= 200 - ScrollFade.length + 1 }
        await reach(2) { abs($0.minY - ScrollFade.length) <= 1 }
        await reach(29) { abs($0.maxY - 200) <= 1 }
        await reach(0) { abs($0.minY) <= 1 }
    }
}
