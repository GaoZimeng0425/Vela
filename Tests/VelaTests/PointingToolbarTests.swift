import AppKit
import Session
import StatusSurface
import Testing
import TestWaits
@testable import Vela

// MARK: - 假件

/// 假面板:记录摆位与呈现,不碰真窗口
@MainActor
final class FakeToolbarPanel: ToolbarPaneling {
    /// 内容尺寸可变:「已选」行变多、窗随内容长要用
    var contentSize: CGSize
    var isVisible = false
    private(set) var frames: [NSRect] = []
    private(set) var showCount = 0

    init(contentSize: CGSize) {
        self.contentSize = contentSize
    }

    func setFrame(_ frame: NSRect, display: Bool) { frames.append(frame) }
    func orderFrontRegardless() { isVisible = true; showCount += 1 }
    func orderOut() { isVisible = false }
}

/// 测试侧引用盒子(闭包要往里追加,得有引用语义)
@MainActor
private final class Box<Value> {
    var value: Value
    init(_ value: Value) { self.value = value }
}

@MainActor
private func makeToolbar(size: CGSize) -> (PointingToolbar, Box<[FakeToolbarPanel]>) {
    let panels = Box<[FakeToolbarPanel]>([])
    let toolbar = PointingToolbar(makePanel: { _ in
        let fake = FakeToolbarPanel(contentSize: size)
        panels.value.append(fake)
        return fake
    })
    return (toolbar, panels)
}

// MARK: - 摆位(frame 的四条规则)

@Suite("PointingToolbarFrame", .windowTurn, .timeLimit(.minutes(5)))
@MainActor
struct PointingToolbarFrameTests {
    private let size = CGSize(width: 120, height: 44)
    private let visible = NSRect(x: 0, y: 0, width: 1000, height: 800)

    @Test("右边放得下:贴卡右缘隔一道间距,竖直与卡居中")
    func rightSideVerticallyCentered() {
        let card = NSRect(x: 100, y: 300, width: 400, height: 100)
        #expect(PointingToolbar.frame(beside: card, in: visible, size: size)
            == NSRect(x: 512, y: 328, width: 120, height: 44))
    }

    @Test("竖直方向夹进可用区域:卡贴底、贴顶时工具栏不出屏")
    func verticalClampsIntoVisible() {
        // 卡贴底:居中会探出下缘,夹回可用区域底
        let low = NSRect(x: 100, y: 0, width: 400, height: 40)
        #expect(PointingToolbar.frame(beside: low, in: visible, size: size).minY == 0)
        // 卡贴顶:居中会探出上缘,夹回可用区域顶
        let high = NSRect(x: 100, y: 740, width: 400, height: 90)
        #expect(PointingToolbar.frame(beside: high, in: visible, size: size)
            == NSRect(x: 512, y: 756, width: 120, height: 44))
    }

    @Test("右边放不下、左边放得下:贴卡左缘")
    func leftSideWhenRightDoesntFit() {
        let card = NSRect(x: 600, y: 300, width: 380, height: 100)
        #expect(PointingToolbar.frame(beside: card, in: visible, size: size)
            == NSRect(x: 468, y: 328, width: 120, height: 44))
    }

    @Test("两边都放不下:贴可用区域右缘,挪到卡的上沿之上")
    func aboveCardWhenNeitherSideFits() {
        let card = NSRect(x: 0, y: 300, width: 1000, height: 100)
        #expect(PointingToolbar.frame(beside: card, in: visible, size: size)
            == NSRect(x: 880, y: 412, width: 120, height: 44))
    }

    @Test("上沿之上放不下:夹回可用区域")
    func aboveClampsBackIntoVisible() {
        let card = NSRect(x: 0, y: 700, width: 1000, height: 100)
        #expect(PointingToolbar.frame(beside: card, in: visible, size: size)
            == NSRect(x: 880, y: 756, width: 120, height: 44))
    }

    @Test("卡贴着屏边:贴右屏边的宽卡走左边;贴左屏边的窄卡照常走右边")
    func cardFlushWithScreenEdge() {
        let flushRight = NSRect(x: 520, y: 300, width: 480, height: 100) // maxX == visible.maxX
        #expect(PointingToolbar.frame(beside: flushRight, in: visible, size: size)
            == NSRect(x: 388, y: 328, width: 120, height: 44))
        let flushLeft = NSRect(x: 0, y: 300, width: 200, height: 100) // minX == visible.minX
        #expect(PointingToolbar.frame(beside: flushLeft, in: visible, size: size)
            == NSRect(x: 212, y: 328, width: 120, height: 44))
    }

    @Test("间距默认取 DesignTokens.Spacing.md")
    func defaultGapIsMd() {
        let card = NSRect(x: 100, y: 300, width: 400, height: 100)
        #expect(PointingToolbar.frame(beside: card, in: visible, size: size)
            == PointingToolbar.frame(beside: card, in: visible, size: size, gap: DesignTokens.Spacing.md))
    }
}

// MARK: - 浮出/收起/装填的窗口行为(假面板,不碰真窗口)

@Suite("PointingToolbar", .timeLimit(.minutes(5)))
@MainActor
struct PointingToolbarTests {
    private let size = CGSize(width: 120, height: 44)
    private let visible = NSRect(x: 0, y: 0, width: 1000, height: 800)

    @Test("没摆位就 begin:先不浮出;卡位置报来才浮出在算出的位置上")
    func beginWithoutPlacementWaitsForCardFrame() {
        let (toolbar, panels) = makeToolbar(size: size)
        toolbar.begin(keyLabels: [.pin: "⌥1", .lasso: "⌥2"])
        #expect(panels.value.isEmpty) // 没位置:连面板都不建

        let card = NSRect(x: 100, y: 300, width: 400, height: 100)
        toolbar.layout(beside: card, in: visible)
        #expect(panels.value.count == 1)
        let panel = panels.value[0]
        #expect(panel.isVisible)
        #expect(panel.showCount == 1)
        #expect(panel.frames.last == PointingToolbar.frame(beside: card, in: visible, size: size))
    }

    @Test("没浮出时 layout 只记下位置;begin 用记下的位置浮出")
    func layoutBeforeBeginOnlyRecords() {
        let (toolbar, panels) = makeToolbar(size: size)
        let card = NSRect(x: 100, y: 300, width: 400, height: 100)
        toolbar.layout(beside: card, in: visible)
        #expect(panels.value.isEmpty) // 没浮出:不建面板、不显示

        toolbar.begin(keyLabels: [:])
        #expect(panels.value.count == 1)
        #expect(panels.value[0].isVisible)
        #expect(panels.value[0].frames.last == PointingToolbar.frame(beside: card, in: visible, size: size))
    }

    @Test("浮出后玻璃卡挪了:跟着挪,不重复置前")
    func layoutMovesVisiblePanelWithoutReordering() {
        let (toolbar, panels) = makeToolbar(size: size)
        toolbar.begin(keyLabels: [:])
        let first = NSRect(x: 100, y: 300, width: 400, height: 100)
        toolbar.layout(beside: first, in: visible)
        #expect(panels.value[0].showCount == 1)

        let second = NSRect(x: -1000, y: 400, width: 380, height: 90) // 换到左边一块窄卡
        let secondVisible = NSRect(x: -2000, y: 0, width: 2000, height: 1000)
        toolbar.layout(beside: second, in: secondVisible)
        #expect(panels.value[0].showCount == 1) // 已在屏上:只挪位
        #expect(panels.value[0].frames.count == 2)
        #expect(panels.value[0].frames[1] == PointingToolbar.frame(beside: second, in: secondVisible, size: size))
    }

    @Test("end 收起;之后的 layout 只记位置;再 begin 用新位置浮出")
    func endHidesAndLayoutAfterEndOnlyRecords() throws {
        let (toolbar, panels) = makeToolbar(size: size)
        toolbar.begin(keyLabels: [:])
        toolbar.layout(beside: NSRect(x: 100, y: 300, width: 400, height: 100), in: visible)
        #expect(panels.value[0].isVisible)

        toolbar.end()
        #expect(!panels.value[0].isVisible)

        let newCard = NSRect(x: 600, y: 300, width: 380, height: 100)
        toolbar.layout(beside: newCard, in: visible)
        let panel = try #require(panels.value.first)
        #expect(!panel.isVisible) // 没浮出:只记下位置
        #expect(panel.frames.count == 1) // 没有新的摆位

        toolbar.begin(keyLabels: [:])
        #expect(panel.isVisible)
        #expect(panel.frames.count == 2)
        #expect(panel.frames[1] == PointingToolbar.frame(beside: newCard, in: visible, size: size))
    }

    @Test("装填态:那个工具亮着;nil 都不亮;工具键的图例文字进模型")
    func setLoadedAndKeyLabelsReachTheModel() {
        let (toolbar, _) = makeToolbar(size: size)
        #expect(toolbar.model.loaded == nil)

        toolbar.setLoaded(.lasso)
        #expect(toolbar.model.loaded == .lasso)
        toolbar.setLoaded(nil)
        #expect(toolbar.model.loaded == nil)

        toolbar.begin(keyLabels: [.pin: "⌥1"])
        #expect(toolbar.model.keyLabels == [.pin: "⌥1"])
    }

    @Test("点按钮:模型转给 onTap")
    func tapRelayForwardsToOnTap() {
        let (toolbar, _) = makeToolbar(size: size)
        let taps = Box<[PointingTool]>([])
        toolbar.onTap = { taps.value.append($0) }

        toolbar.model.onTap?(.pin)
        toolbar.model.onTap?(.lasso)
        #expect(taps.value == [.pin, .lasso])
    }

    @Test("底部中央的摆法(对话窗口那路的胶囊):纯函数摆到屏底中央、离屏底同距;place 浮出前只记账,浮出用它")
    func bottomCenterPlacement() {
        let frame = PointingToolbar.frame(bottomCenterIn: visible, margin: 48, size: size)
        #expect(frame == NSRect(x: visible.midX - size.width / 2, y: visible.minY + 48, width: size.width, height: size.height))

        let (toolbar, panels) = makeToolbar(size: size)
        toolbar.layout(bottomCenterIn: visible, margin: 48)
        #expect(panels.value.isEmpty) // 没浮出:不建面板
        toolbar.begin(keyLabels: [:], mode: .chat)
        #expect(panels.value[0].isVisible)
        #expect(panels.value[0].frames.last == frame) // 浮在屏底中央
        #expect(toolbar.model.mode == .chat)
    }

    @Test("关闭钮只在对话窗口那路的胶囊上;点了转给 onClose")
    func closeButtonOnlyOnChatCapsule() {
        let (toolbar, _) = makeToolbar(size: size)
        let closes = Box<Int>(0)
        toolbar.onClose = { closes.value += 1 }
        toolbar.model.onClose?()
        #expect(closes.value == 1) // 模型转给 toolbar 的出口
        // 按钮的显隐在视图里,真窗口的读屏对拍在 Panel 套件(capuleCloseButtonReadsLabel)
    }
}

// MARK: - 真面板的配置(建出来断言,不上屏)

@Suite("PointingToolbarPanel", .windowTurn, .timeLimit(.minutes(5)))
@MainActor
struct PointingToolbarPanelTests {
    @Test("绝不夺焦;透明、系统投影、整条可点;创建即隐藏")
    func realPanelNeverBecomesKeyOrMainAndIsOverlayReady() {
        let hosting = PointingToolbarHostingView(rootView: PointingToolbarView(model: PointingToolbarModel()))
        let panel = PointingToolbar.makeRealPanel(contentView: hosting)
        // 已知坑:nonactivating 的 NSPanel canBecomeKey 默认 true —— 子类重写必须生效
        #expect(!panel.canBecomeKey)
        #expect(!panel.canBecomeMain)
        #expect(panel.styleMask.contains(.borderless) && panel.styleMask.contains(.nonactivatingPanel))
        #expect(panel.level == .floating)
        #expect(panel.collectionBehavior == [.canJoinAllSpaces, .fullScreenAuxiliary])
        #expect(!panel.isOpaque)
        #expect(panel.backgroundColor == .clear)
        #expect(panel.hasShadow) // 卡自己不画投影,系统跟着卡的轮廓画
        #expect(!panel.ignoresMouseEvents)
        #expect(!panel.isReleasedWhenClosed)
        #expect(!panel.isVisible)
        #expect(hosting.acceptsFirstMouse(for: nil)) // 不成 key 的窗口第一下点击不被吞
    }

    @Test("读屏:窗口有名字;装填着的那个报「选中」,别的不报")
    func readsSelection() async throws {
        let model = PointingToolbarModel()
        model.loaded = .lasso
        let hosting = PointingToolbarHostingView(rootView: PointingToolbarView(model: model))
        let panel = PointingToolbar.makeRealPanel(contentView: hosting)
        #expect(panel.accessibilityTitle() == "指点工具栏")
        /// 几个键现在各报没报「选中」
        func selected() -> [Bool] {
            hosting.layoutSubtreeIfNeeded()
            var found: [Bool] = []
            func walk(_ element: Any) {
                guard let element = element as? NSObject else { return }
                func read(_ key: String, _ getter: String) -> Any? { element.responds(to: NSSelectorFromString(getter)) ? element.value(forKey: key) : nil }
                if read("accessibilityRole", "accessibilityRole") as? String == NSAccessibility.Role.button.rawValue {
                    found.append(read("accessibilitySelected", "isAccessibilitySelected") as? Bool ?? false)
                }
                (read("accessibilityChildren", "accessibilityChildren") as? [Any])?.forEach(walk)
            }
            walk(hosting)
            return found
        }
        func settles(_ expected: [Bool]) async -> Bool {
            await TestWaits.untilOnMain(within: ChatWindowApprovalProbe.patience, every: .milliseconds(50)) { selected() == expected }
        }
        await ChatWindowApprovalProbe.reading {
            #expect(await settles([false, true, false, false]), "\(selected())")
            model.loaded = nil
            #expect(await settles([false, false, false, false]), "\(selected())")
            // 装填着的换成实心图标,这一条不能因此变宽:窗口大小只在浮出时定
            let idle = hosting.fittingSize
            for tool in PointingTool.allCases {
                model.loaded = tool
                hosting.layoutSubtreeIfNeeded()
                #expect(hosting.fittingSize == idle, "\(tool)")
            }
        }
    }

    @Test("内容尺寸取自 SwiftUI 内容的理想尺寸")
    func contentSizeComesFromHostingFittingSize() {
        let hosting = PointingToolbarHostingView(rootView: PointingToolbarView(model: PointingToolbarModel()))
        let panel = RealToolbarPanel(panel: PointingToolbar.makeRealPanel(contentView: hosting), hosting: hosting)
        #expect(panel.contentSize == hosting.fittingSize)
        #expect(panel.contentSize.width > 0)
    }

    @Test("关闭钮只在对话窗口那路的胶囊上(第 4 粒),读屏念「结束指点,回到对话窗口」")
    func capsuleCloseButtonReadsLabel() async throws {
        /// 读出整条按钮的无障碍标签(按排版先后)
        func labels(of mode: PointingToolbarModel.Mode) -> [String] {
            let model = PointingToolbarModel()
            model.mode = mode
            let hosting = PointingToolbarHostingView(rootView: PointingToolbarView(model: model))
            hosting.layoutSubtreeIfNeeded()
            var found: [String] = []
            func walk(_ element: Any) {
                guard let element = element as? NSObject else { return }
                func read(_ key: String, _ getter: String) -> Any? { element.responds(to: NSSelectorFromString(getter)) ? element.value(forKey: key) : nil }
                if read("accessibilityRole", "accessibilityRole") as? String == NSAccessibility.Role.button.rawValue {
                    found.append(read("accessibilityLabel", "accessibilityLabel") as? String ?? "")
                }
                (read("accessibilityChildren", "accessibilityChildren") as? [Any])?.forEach(walk)
            }
            walk(hosting)
            return found
        }
        // 读屏的树里除按钮还夹着别的元素:断言抓本质——关闭钮只有对话窗口那路有、念那句
        await ChatWindowApprovalProbe.reading {
            let chat = labels(of: .chat)
            #expect(chat.contains("结束指点,回到对话窗口"), "\(chat)")
            let voice = labels(of: .voice)
            #expect(!voice.contains("结束指点,回到对话窗口"), "\(voice)")
        }
    }
}

// MARK: - 工具栏跟装填态的锚(PointingSurface 真实现,ADR-0049 真机反馈)

@Suite("PointingSurfaceAnchor", .timeLimit(.minutes(5)))
@MainActor
struct PointingSurfaceAnchorTests {
    private let size = CGSize(width: 120, height: 44)
    private let panelCard = NSRect(x: 40, y: 500, width: 300, height: 120)
    private let chatCard = NSRect(x: 200, y: 60, width: 440, height: 580)
    private let visible = NSRect(x: 0, y: 0, width: 1512, height: 982)

    private final class Panels {
        var list: [FakeToolbarPanel] = []
    }

    /// 真实现 + 假面板的工具栏:锚逻辑是生产代码,只有窗是假的
    private func makeSurface() -> (PointingSurface, PointingToolbar, Panels) {
        let panels = Panels()
        let toolbar = PointingToolbar(makePanel: { _ in
            let fake = FakeToolbarPanel(contentSize: self.size)
            panels.list.append(fake)
            return fake
        })
        return (PointingSurface(keyLabels: { [:] }, makeToolbar: { toolbar }), toolbar, panels)
    }

    @Test("两个摆法源各记各的:对话窗口报的摆法不把状态浮窗旁的工具栏拉走;换主后切过去")
    func toolbarFollowsArmingAnchor() {
        let (surface, _, panels) = makeSurface()
        // 对话窗口先报摆法(批还没开):只记账,面板不建
        surface.layout(beside: chatCard, in: visible, from: .chatWindow)
        #expect(panels.list.isEmpty)
        // 对话窗口那路开批:浮出在对话窗口旁
        surface.begin(.draft(owner: 1))
        let panel = panels.list[0]
        #expect(panel.isVisible)
        #expect(panel.frames.last == PointingToolbar.frame(beside: chatCard, in: visible, size: size))
        // 状态浮窗报位置:工具栏不归它,只记账、不动
        surface.layout(beside: panelCard, in: visible, from: .statusPanel)
        #expect(panel.frames.count == 1)
        // 按住说话开批接手装填态:工具栏切回状态浮窗旁
        surface.begin(.voice(owner: 2))
        #expect(panel.frames.last == PointingToolbar.frame(beside: panelCard, in: visible, size: size))
        // 对话窗口那路夺回(同号接手装填态):又切回对话窗口旁
        surface.retakeArm(.draft(owner: 1))
        #expect(panel.frames.last == PointingToolbar.frame(beside: chatCard, in: visible, size: size))
    }

    @Test("胶囊的摆法:窗口原屏底部中央,离屏底与状态浮窗同距;状态浮窗那路报位置不拉走它")
    func capsulePlacementBottomCenter() {
        let (surface, _, panels) = makeSurface()
        // 对话窗口那路报屏(收窗之前):记的是底部中央的摆法
        surface.layoutCapsule(bottomCenterIn: visible, margin: 48)
        surface.begin(.draft(owner: 1))
        let panel = panels.list[0]
        #expect(panel.frames.last == PointingToolbar.frame(bottomCenterIn: visible, margin: 48, size: size))
        // 状态浮窗那路报位置:不归它,胶囊不动
        surface.layout(beside: panelCard, in: visible, from: .statusPanel)
        #expect(panel.frames.count == 1)
        // 按住说话开批接手装填态:工具栏切回状态浮窗旁;再夺回又回屏底中央
        surface.begin(.voice(owner: 2))
        #expect(panel.frames.last == PointingToolbar.frame(beside: panelCard, in: visible, size: size))
        surface.retakeArm(.draft(owner: 1))
        #expect(panel.frames.last == PointingToolbar.frame(bottomCenterIn: visible, margin: 48, size: size))
    }

    @Test("胶囊的关闭钮经 Surface 转出来")
    func capsuleCloseRelay() {
        let (surface, toolbar, panels) = makeSurface()
        surface.layoutCapsule(bottomCenterIn: visible, margin: 48)
        surface.begin(.draft(owner: 1))
        #expect(panels.list[0].isVisible)
        var closed = 0
        surface.onCapsuleClose = { closed += 1 }
        // 视图里关闭钮的 action 就是这一下(模型中继到 toolbar 再到 Surface)
        toolbar.model.onClose?()
        #expect(closed == 1)
    }
}
