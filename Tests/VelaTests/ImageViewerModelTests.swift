import AppKit
import Testing
import TestWaits
@testable import Vela

/// 看大图的行为:翻页、取图与重试、点按、收回、键盘。图由桩给
@MainActor
@Suite("看大图的行为", .windowTurn, .timeLimit(.minutes(5)))
struct ImageViewerModelTests {
    @Test("左右键翻页,两头到头不动;翻页后缩放归位")
    func paging() throws {
        let stage = try Stage(count: 3)
        defer { stage.close() }
        #expect(stage.model.counter == "1 / 3")
        #expect(stage.press(.left) && stage.model.index == 0)
        stage.model.toggleZoom(at: CGPoint(x: 500, y: 350))
        #expect(stage.model.zoom.isZoomed)
        #expect(stage.press(.right) && stage.model.zoom == .fit)
        for _ in 0..<5 { _ = stage.press(.right) }
        #expect(stage.model.index == 2 && stage.model.counter == "3 / 3")
    }

    @Test("只有一张不写页码")
    func single() throws {
        let stage = try Stage(count: 1)
        defer { stage.close() }
        #expect(stage.model.counter == nil)
    }

    @Test("放大后才能拖")
    func zoomAndPan() throws {
        let stage = try Stage(count: 1)
        defer { stage.close() }
        stage.model.pan(by: CGSize(width: 50, height: 0))
        #expect(stage.model.zoom == .fit)
        stage.model.magnify(by: 1, at: CGPoint(x: 500, y: 350))
        stage.model.pan(by: CGSize(width: 50, height: 0))
        #expect(stage.model.zoom == ImageZoom(scale: 2, offset: CGSize(width: 50, height: 0)))
    }

    @Test("没取到点一下重试,真的又取了一次")
    func retry() async throws {
        let stage = try Stage(count: 1, failures: 1)
        defer { stage.close() }
        await wait { if case .failed = stage.model.loads[0] { true } else { false } }
        stage.model.retry()
        await wait { stage.model.picture(0) != nil }
        #expect(await stage.loader.requests.count == 2)
    }

    @Test("点黑底关掉,点在图上不关")
    func clicking() throws {
        let stage = try Stage(count: 1)
        defer { stage.close() }
        stage.model.click(at: CGPoint(x: 500, y: 350))
        #expect(stage.model.isOpen)
        stage.model.click(at: CGPoint(x: 500, y: 40))
        #expect(!stage.model.isOpen)
    }

    @Test("收回落回原位,裁过的方框里图的比例不变")
    func lands() throws {
        let stage = try Stage(count: 1)
        defer { stage.close() }
        stage.home.frames[stage.places[0]] = CGRect(x: 600, y: 100, width: 52, height: 52)
        _ = stage.press(.escape)
        #expect(stage.model.frame(ofPage: 0) == CGRect(x: 600, y: 548, width: 52, height: 52))
        #expect(stage.model.drawnSize(ofPage: 0) == CGSize(width: 104, height: 52))
        #expect(stage.model.imageOpacity == 1)
    }

    @Test("原位没了:留在原地淡出")
    func fadesWhenGone() throws {
        let stage = try Stage(count: 1)
        defer { stage.close() }
        stage.home.frames = [:]
        _ = stage.press(.escape)
        #expect(stage.model.frame(ofPage: 0) == CGRect(x: 0, y: 100, width: 1000, height: 500))
        #expect(stage.model.imageOpacity == 0)
    }

    @Test("减少动态效果:不从原位飞出来,只淡入淡出")
    func reducedMotion() throws {
        let stage = try Stage(count: 1, reducesMotion: true, arrives: false)
        defer { stage.close() }
        let centered = CGRect(x: 0, y: 100, width: 1000, height: 500)
        #expect(stage.model.frame(ofPage: 0) == centered && stage.model.imageOpacity == 0)
        stage.model.arrive()
        #expect(stage.model.imageOpacity == 1)
        _ = stage.press(.escape)
        #expect(stage.model.frame(ofPage: 0) == centered && stage.model.imageOpacity == 0)
    }

    @Test("双击原图多出来的几下不算数;之后单独点黑底照常关")
    func leftoverClicks() throws {
        let stage = try Stage(count: 1)
        defer { stage.close() }
        let center = NSPoint(x: 500, y: 350)
        let backdrop = NSPoint(x: 200, y: 40)
        try stage.click(at: center, count: 2)
        #expect(stage.model.zoom == .fit)
        try stage.click(at: backdrop, count: 2)
        try stage.click(at: backdrop, count: 3)
        #expect(stage.model.isOpen)
        try stage.click(at: center)
        try stage.click(at: center, count: 2)
        #expect(stage.model.zoom.isZoomed)
        try stage.click(at: center)
        try stage.click(at: center, count: 2)
        try stage.click(at: backdrop)
        #expect(!stage.model.isOpen)
    }

    @Test("Esc 收回途中再按也不漏下去;收完层撤干净、isMovable 还原、Esc 让出与归还各一次")
    func escape() async throws {
        let stage = try Stage(count: 1)
        defer { stage.close() }
        #expect(!stage.window.isMovable && stage.yields == [true])
        #expect(stage.press(.escape) && stage.press(.escape))
        await wait { !stage.center.isPresented }
        #expect(!stage.press(.escape))
        #expect(stage.overlay == nil && stage.window.isMovable && stage.home.isRestored)
        #expect(stage.yields == [true, false])
    }

    @Test("收回途中直接收掉再开一张:上一张迟到的收尾不动新的")
    func dismissThenReopen() async throws {
        let stage = try Stage(count: 1)
        defer { stage.close() }
        _ = stage.press(.escape)
        stage.center.dismissNow()
        stage.present()
        let second = try #require(stage.center.model)
        try await Task.sleep(for: .milliseconds(400))
        #expect(stage.center.model === second && stage.yields == [true, false, true])
    }

    @Test("收掉后整个状态放得掉:直接收与带动画收两条路")
    func released() async throws {
        for animated in [false, true] {
            let stage = try Stage(count: 1)
            defer { stage.close() }
            weak var model = stage.center.model
            stage.forgetModel()
            if animated { _ = stage.press(.escape) } else { stage.center.dismissNow() }
            await wait { !stage.center.isPresented && model == nil }
            #expect(model == nil, "带动画:\(animated)")
        }
    }

    @Test("换了对话:有原位也不飞过去,原地淡出")
    func fadesWithoutLanding() throws {
        let stage = try Stage(count: 1)
        defer { stage.close() }
        stage.center.close(lands: false)
        #expect(stage.model.frame(ofPage: 0) == CGRect(x: 0, y: 100, width: 1000, height: 500))
        #expect(stage.model.imageOpacity == 0)
    }

    @Test("改草稿的 ⌘X、⌘Z、⇧⌘Z 同 ⌘V 一样吃掉")
    func editingKeys() throws {
        let stage = try Stage(count: 1)
        defer { stage.close() }
        #expect(stage.press(.cut, modifiers: .command) && stage.press(.undo, modifiers: .command))
        #expect(stage.press(.undo, modifiers: [.command, .shift]))
    }

    @Test("单键与 ⌘V 归大图,别的 ⌘ 组合键照常走菜单")
    func keys() throws {
        let stage = try Stage(count: 1)
        defer { stage.close() }
        #expect(stage.press(.letter))
        #expect(stage.press(.paste, modifiers: .command))
        #expect(!stage.press(.letter, modifiers: .command))
    }

    @Test("盖住整个窗口连同标题栏")
    func coversTitlebar() throws {
        let stage = try Stage(count: 1)
        defer { stage.close() }
        let overlay = try #require(stage.overlay)
        let canvas = try #require(overlay.superview)
        for point in [NSPoint(x: 20, y: 690), NSPoint(x: 980, y: 690), NSPoint(x: 500, y: 300)] {
            let hit = try #require(canvas.hitTest(canvas.convert(point, from: nil)))
            #expect(hit.isDescendant(of: overlay), "\(point)")
        }
    }

    private func wait(_ condition: @MainActor () -> Bool) async {
        _ = await TestWaits.untilOnMain(condition)
    }
}

/// 一扇 1000×700 的窗口,里面已经打开了大图(窗口不上屏)
@MainActor
private final class Stage {
    enum Key: String {
        case left = "\u{F702}"
        case right = "\u{F703}"
        case escape = "\u{1B}"
        case letter = "a"
        case paste = "v"
        case cut = "x"
        case undo = "z"
    }

    let window: NSWindow
    let center: ImageViewerCenter
    let loader: ViewerStubLoader
    let home = ViewerStubHome()
    let places: [AttachmentPlace]
    private(set) var yields: [Bool] = []
    private var opened: ImageViewerModel?

    var model: ImageViewerModel { opened! }

    func forgetModel() { opened = nil }

    init(count: Int, failures: Int = 0, reducesMotion: Bool = false, arrives: Bool = true) throws {
        _ = NSApplication.shared
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 700),
                          styleMask: [.titled, .closable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        loader = ViewerStubLoader(failures: failures)
        center = ImageViewerCenter(loader: loader)
        places = (0..<count).map { _ in .draft(UUID()) }
        home.frames = [places[0]: CGRect(x: 100, y: 100, width: 200, height: 100)]
        center.reducesMotion = { reducesMotion }
        center.yieldEscape = { [weak self] in self?.yields.append($0) }
        present()
        opened = try #require(center.model)
        if arrives { model.arrive() }
    }

    func present() {
        center.present(places.map { ViewerImages.image($0) }, opening: places[0], from: home, in: window)
    }

    func close() {
        center.dismissNow()
        window.close()
    }

    var overlay: NSView? {
        window.contentView?.superview?.subviews.first { $0 is ImageViewerHostView }
    }

    /// 返回大图有没有把这个键收下
    func press(_ key: Key, modifiers: NSEvent.ModifierFlags = []) -> Bool {
        guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
                                           windowNumber: window.windowNumber, context: nil, characters: key.rawValue,
                                           charactersIgnoringModifiers: key.rawValue, isARepeat: false, keyCode: 0) else {
            Issue.record("造不出键盘事件")
            return false
        }
        return center.handleKeyDown(event)
    }

    /// 合成一次鼠标按下、抬起,直接交给大图的事件面;count = 连击里的第几下
    func click(at point: NSPoint, count: Int = 1) throws {
        let canvas = try #require(window.contentView?.superview)
        canvas.layoutSubtreeIfNeeded()
        let surface = try #require(canvas.hitTest(point) as? ImageViewerEventView, "\(point) 点到的不是大图")
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0,
                                                        windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                                        clickCount: count, pressure: 1))
            if type == .leftMouseDown { surface.mouseDown(with: event) } else { surface.mouseUp(with: event) }
        }
    }
}
