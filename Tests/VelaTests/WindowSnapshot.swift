import AppKit
import ScreenCaptureKit
import Testing
import TestWaits

/// 上屏留影:玻璃与渐变模糊离屏画不出来,得真的开窗。背后垫一扇自己的底窗(白 / 灰 / 黑),只截本进程自己的窗口,
/// 走系统给本进程自截的入口(`SCShareableContent.currentProcess`),不要录屏权限。
/// 平时不跑:给了环境变量 VELA_CHAT_SHOTS(存图的目录)才开窗,窗口在屏幕右下角闪几秒。
/// 用 `--filter SnapshotTests` 单独跑:它真的开设置窗口、改层级,与比窗口次序的测试(ChatWindowPinTests)一起跑会互相干扰
@MainActor
enum WindowSnapshot {
    nonisolated static let directory = ProcessInfo.processInfo.environment["VELA_CHAT_SHOTS"].map { URL(fileURLWithPath: $0) }
    /// 图里窗口四周露出多少底窗
    static let margin: CGFloat = 30

    /// 把 `window` 摆到右下角、背后垫一块纯色,摆好场景(`arrange`)之后截成 `name`;截下来的图也交回去。
    /// 外观写死在这扇窗上(默认深色),截出来的不随跑的那台机器的系统设置变
    @discardableResult
    static func shoot(_ window: NSWindow, behind: String, as name: String, dark: Bool = true,
                      arrange: () async throws -> Void) async throws -> NSBitmapImageRep {
        let directory = try #require(directory)
        let screen = try #require(NSScreen.main)
        let size = window.frame.size
        var area = NSRect(x: screen.visibleFrame.maxX - size.width - margin * 2 - 20, y: screen.visibleFrame.minY + 10,
                          width: size.width + margin * 2, height: size.height + margin * 2)
        let back = NSWindow(contentRect: area, styleMask: [.borderless], backing: .buffered, defer: false)
        back.isReleasedWhenClosed = false
        back.backgroundColor = ["white": .white, "grey": NSColor(srgbRed: 0.5, green: 0.5, blue: 0.5, alpha: 1)][behind] ?? .black
        defer { back.close() }
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.setFrameOrigin(NSPoint(x: area.minX + margin, y: area.minY + margin))
        back.orderFrontRegardless()
        window.orderFrontRegardless()
        try await arrange()
        window.contentView?.layoutSubtreeIfNeeded()
        // 有的窗口自己定位置(状态浮窗一排版就吸到屏幕底部):底窗跟过去,按它停下的地方截
        area = window.frame.insetBy(dx: -margin, dy: -margin)
        back.setFrame(area, display: true)
        try await Task.sleep(for: .seconds(1)) // 玻璃与过渡画好:窗口服务那一侧没有信号可等
        let tag = ProcessInfo.processInfo.environment["VELA_CHAT_SHOTS_TAG"] ?? "now"
        let file = directory.appendingPathComponent("\(tag)-\(name)-\(behind)\(dark ? "" : "-light").png")
        let picture = try await capture([back, window], area: area, on: screen, to: file)
        #expect(try !isBlank(picture), "\(file.lastPathComponent):拍到的只有底窗,窗口停在 \(window.frame),截的是 \(area)")
        return picture
    }

    /// 窗口该在的那一块里只有底窗的颜色(顶多带一点影子):窗口没拍进来。有字就一定有对比
    static func isBlank(_ picture: NSBitmapImageRep) throws -> Bool {
        let size = CGSize(width: CGFloat(picture.pixelsWide) / 2, height: CGFloat(picture.pixelsHigh) / 2)
        return try OffscreenInk(picture, scale: 2, in: CGRect(origin: .zero, size: size).insetBy(dx: margin, dy: margin)).contrast < 2
    }

    /// 往上滚到离最上面 `offset` 点处。滚轮事件直接交给列表(不发给系统),按「用户自己滚的」算,列表不会又跟回底
    static func wheel(_ list: NSScrollView, upTo offset: CGFloat) async {
        _ = await TestWaits.untilOnMain(every: .milliseconds(16)) {
            let left = list.contentView.bounds.minY - offset
            guard left > 0.5 else { return true }
            if let wheel = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: Int32(min(30, left.rounded(.up))), wheel2: 0, wheel3: 0),
               let event = NSEvent(cgEvent: wheel) {
                list.scrollWheel(with: event)
            }
            return false
        }
        // 滚轮有余量,停的地方差十来点:最后摆准,每次截到同一处
        list.contentView.scroll(to: NSPoint(x: 0, y: offset))
        list.reflectScrolledClipView(list.contentView)
    }

    /// 单次截屏最多等多久
    static let captureLimit: Duration = .seconds(20)

    struct CaptureStuck: Error, CustomStringConvertible {
        let limit: Duration
        var description: String { "停在系统截屏:等了 \(limit) 没回话,这张没拍成。先看是不是还有别处在截" }
    }

    private final class Taken { var picture: NSBitmapImageRep? }

    /// 系统截屏那一头不回话时也不认取消,到上限就不等它了,免得一直挂到外层的时限
    static func withinLimit(_ limit: Duration = captureLimit, _ work: @escaping @MainActor () async throws -> Void) async throws {
        let shot = Task { try await work() }
        do {
            try await TestWaits.result(shot, within: limit)
        } catch is TestWaits.TimedOut {
            throw CaptureStuck(limit: limit)
        }
    }

    private static func capture(_ windows: [NSWindow], area: NSRect, on screen: NSScreen, to file: URL) async throws -> NSBitmapImageRep {
        let taken = Taken()
        try await withinLimit { taken.picture = try await grab(windows, area: area, on: screen, to: file) }
        return try #require(taken.picture)
    }

    private static func grab(_ windows: [NSWindow], area: NSRect, on screen: NSScreen, to file: URL) async throws -> NSBitmapImageRep {
        let content = try await SCShareableContent.currentProcess
        let ids = Set(windows.map { CGWindowID($0.windowNumber) })
        let displayID = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
        let display = try #require(content.displays.first { $0.displayID == displayID })
        let filter = SCContentFilter(display: display, including: content.windows.filter { ids.contains($0.windowID) })
        let config = SCStreamConfiguration()
        config.sourceRect = CGRect(x: area.minX - screen.frame.minX, y: screen.frame.maxY - area.maxY,
                                   width: area.width, height: area.height)
        config.width = Int(area.width * 2)
        config.height = Int(area.height * 2)
        config.showsCursor = false
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        let picture = NSBitmapImageRep(cgImage: image)
        try #require(picture.representation(using: .png, properties: [:])).write(to: file)
        #expect(content.windows.filter { ids.contains($0.windowID) }.count == windows.count)
        return picture
    }

    /// 离窗口顶 `row`(点,可以是半点)的那一行像素有多锐:`columns`(点)里左右相邻两个像素亮度差的平均。不和上下行取平均:
    /// 差一行像素的硬边,一平均就看不见了
    static func sharpness(of picture: NSBitmapImageRep, row: CGFloat, columns: Range<CGFloat>) throws -> Double {
        let light = try light(of: picture, row: row, columns: columns)
        return zip(light, light.dropFirst()).map { abs($0 - $1) }.reduce(0, +) / Double(light.count - 1)
    }

    /// 离窗口顶 `row`(点,可以是半点)的那一行像素,`columns`(点)里从左到右各有多亮(0–1)
    static func light(of picture: NSBitmapImageRep, row: CGFloat, columns: Range<CGFloat>) throws -> [Double] {
        let y = Int((margin + row) * 2)
        return try (Int((margin + columns.lowerBound) * 2)..<Int((margin + columns.upperBound) * 2)).map { x in
            let color = try #require(picture.colorAt(x: x, y: y))
            return Double(color.redComponent + color.greenComponent + color.blueComponent) / 3
        }
    }
}
