import AgentCore
import AppKit
import SessionCore
import SwiftUI
import Testing
import TestTempRoot
@testable import Session
@testable import StatusSurface
@testable import Vela

/// 五类窗口都跟着系统的深浅色走,开着的时候切换也当场跟着变(苹果规范 dark-mode.md)。
/// 切的是测试进程自己的应用外观,不动用户的系统设置;从切换到换回来不让出主线程,同一个进程里别的测试看不到
@MainActor
@Suite("Appearance 跟随系统深浅色", .serialized, .windowTurn, .timeLimit(.minutes(5)))
struct AppearanceFollowTests {
    /// 同一扇开着的窗依次切到浅、深、浅:底跟着翻面,字一直读得清,切回来和原先一样。`region` 是要量的那一块
    private func expectFollows(_ window: NSWindow, in region: CGRect? = nil, sourceLocation: SourceLocation = #_sourceLocation) throws {
        #expect(window.appearance == nil, "窗口自己写死了外观", sourceLocation: sourceLocation)
        let before = NSApp.appearance
        defer { NSApp.appearance = before }
        let looks = try [NSAppearance.Name.aqua, .darkAqua, .aqua].map { name in
            NSApp.appearance = NSAppearance(named: name)
            return try OffscreenInk(try #require(window.contentView), in: region)
        }
        // 浅色的玻璃垫的是黑桌面那一档(见 OffscreenInk),所以底只到 0.5 上下
        #expect(looks[0].background.luminance > 0.45 && looks[1].background.luminance < 0.05, "\(looks.map(\.background))", sourceLocation: sourceLocation)
        #expect(looks.allSatisfy { $0.contrast >= 4.5 }, "\(looks.map(\.contrast))", sourceLocation: sourceLocation)
        #expect(looks[2].background == looks[0].background && looks[2].contrast == looks[0].contrast, sourceLocation: sourceLocation)
    }

    @Test("对话窗口:顶栏与消息")
    func chat() async throws {
        let usage = SessionCore.TokenUsage(inputTokens: 24_000, outputTokens: 10) // 顶栏有字要靠它
        let feed = try ChatWindowFixture.conversation(rounds: 2, usage: usage)
        try await ChatWindowFixture.withWindow(feed: feed, size: NSSize(width: 440, height: 580)) { _, window in
            try expectFollows(window, in: CGRect(x: 60, y: 14, width: 100, height: 26)) // 顶栏的容量条与字
            try expectFollows(window, in: CGRect(x: 80, y: 95, width: 320, height: 34)) // 用户的气泡
            try expectFollows(window, in: CGRect(x: 30, y: 155, width: 320, height: 38)) // 助手的气泡
        }
    }

    @Test("任务小窗")
    func taskWindow() throws {
        _ = NSApplication.shared
        let suite = TestTempRoot.suiteName("appearance")
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let feed = ChatFeed()
        TaskStepSnapshotTests.tasks.forEach(feed.updateTask)
        let panel = TaskPanelController(feed: feed, actions: ChatTaskActions(approvals: nil, stop: { _ in }, stepDetail: { _, _ in nil }), defaults: defaults)
        panel.apply()
        defer { panel.settings.setOpen(false) }
        try expectFollows(try #require(panel.floatingWindow("t1")))
    }

    @Test("状态浮窗:放行卡")
    func statusPanel() throws {
        _ = NSApplication.shared
        let factory = HiddenPanelFactory()
        let controller = StatusPanelController(scheduler: MainQueueDelayScheduler(), factory: factory)
        controller.gateChoices = GateChoices(deny: {}, always: GateAlwaysOption(scope: "普通命令") {}, approve: {})
        controller.show(.awaitingApproval(.one(reason: "执行命令?\ngit status -s")))
        try expectFollows(try #require(factory.window))
    }

    @Test("指点工具栏")
    func toolbar() throws {
        _ = NSApplication.shared
        let model = PointingToolbarModel()
        model.loaded = .lasso
        try expectFollows(PointingToolbar.makeRealPanel(contentView: PointingToolbarHostingView(rootView: PointingToolbarView(model: model))))
    }

    /// 设置窗口是系统的表单窗口,这里量它自己画的那几样:出错与通过的说明行
    @Test("设置页的状态说明:图标带色,字是主色")
    func settingsStatus() throws {
        _ = NSApplication.shared
        let lines = VStack(alignment: .leading) {
            Warning("没连上:地址不对")
            StatusCaption("通了,0.8 秒", symbol: "checkmark.circle.fill", tint: SurfaceColors.green)
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 240, height: 60), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = NSHostingView(rootView: lines.frame(width: 240, height: 60, alignment: .leading)
            .background(Color(nsColor: .windowBackgroundColor)))
        try expectFollows(window)
        try expectFollows(window, in: CGRect(x: 24, y: 0, width: 200, height: 60)) // 图标以外只剩字
    }

    // MARK: - 颜色

    /// 真的按钮放在玻璃卡上,量左边那个图标对它自己的底。系统玻璃上的同一排按钮离屏量不了(见 OffscreenInk),在 AppearanceSnapshotTests 里上屏量
    @Test("放行卡三个按钮的图标:两种外观下都从自己的底上看得出来", arguments: [false, true], [GateCardSize.regular, .compact])
    func gateIconsStandOut(dark: Bool, size: GateCardSize) throws {
        for role in GateButton.Role.allCases {
            let button = GateButton(role: role, size: size) {}.fixedSize().frame(width: 140, height: 40, alignment: .leading)
            let icon = try OffscreenInk.of(button.modifier(GlassCard(castsShadow: false)), size: CGSize(width: 140, height: 40), dark: dark,
                                           in: CGRect(x: 10, y: 12, width: 17, height: 16))
            #expect(icon.contrast >= 3, "\(role.title) \(icon.ink) 在 \(icon.background) 上 \(icon.contrast)")
        }
    }

    /// 浅色下系统的红、橙、蓝、绿在这几种底上只有 1.2–2.5 比 1,所以各有深一档的
    @Test("状态图标:两种外观下都从自己的底上看得出来", arguments: [false, true])
    func stateIconsStandOut(dark: Bool) throws {
        let icons: [(name: String, icon: AnyView, base: Color)] = [
            ("步骤行尾的红叉", AnyView(ActivityFailureMark()), SurfaceColors.fill),
            ("正在处理的圆点", AnyView(Circle().fill(SurfaceColors.orange).frame(width: 12, height: 12)), .clear),
            ("自动放行档的盾牌", AnyView(Image(systemName: "shield.fill").foregroundStyle(SurfaceColors.orangeOnGlass)), SurfaceColors.fillHover),
            ("只读规划档的眼睛", AnyView(Image(systemName: "eye.fill").foregroundStyle(SurfaceColors.blueOnGlass)), SurfaceColors.fillHover),
        ]
        for (name, icon, base) in icons {
            let cell = icon.font(DesignTokens.Typography.iconSm).frame(width: 40, height: 40).background(base).modifier(GlassCard(castsShadow: false))
            let look = try OffscreenInk.of(cell, size: CGSize(width: 40, height: 40), dark: dark, in: CGRect(x: 10, y: 10, width: 20, height: 20))
            #expect(look.contrast >= 3, "\(name) \(look.ink) 在 \(look.background) 上 \(look.contrast)")
        }
    }

    /// 桌面透上来以后、和系统玻璃上的,离屏量不了,在 AppearanceSnapshotTests 里上屏量;这里守住它够读,又比主文字淡
    @Test("说明文字与输入框的占位字:直接压在卡面上、叠了一层填充都读得清,又一眼分得出主次", arguments: [false, true], [false, true])
    func secondaryTextBetween(dark: Bool, filled: Bool) throws {
        func contrast(_ color: Color) throws -> Double {
            let block = Text("█").font(DesignTokens.Typography.body).foregroundStyle(color).frame(width: 40, height: 40)
                .background(filled ? SurfaceColors.fill : .clear)
            return try OffscreenInk.of(block.modifier(GlassCard(castsShadow: false)), size: CGSize(width: 40, height: 40), dark: dark,
                                       in: CGRect(x: 10, y: 10, width: 20, height: 20)).contrast
        }
        let (faint, main) = try (contrast(SurfaceColors.secondaryText), contrast(SurfaceColors.text))
        #expect(faint >= 4.5 && faint <= main * 0.8, "说明文字 \(faint),主文字 \(main)")
    }

    @Test("设置页一节下面的说明:系统给脚注上的颜色太淡,换成说明文字的", arguments: [false, true])
    func settingsFooter(dark: Bool) throws {
        let form = Form { Section { Text("一项") } footer: { SectionFooter("████████") } }.formStyle(.grouped)
        let look = try OffscreenInk.of(form, size: CGSize(width: 300, height: 160), dark: dark, in: CGRect(x: 26, y: 66, width: 100, height: 40))
        #expect(look.contrast >= 4.5, "\(look.ink) 在 \(look.background) 上 \(look.contrast)")
    }

    @Test("上屏留影认得出没拍到窗口的空图:只有底窗、只剩影子都算空")
    func snapshotSpotsBlank() throws {
        func picture(_ draw: () -> Void) throws -> NSBitmapImageRep {
            let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 400, pixelsHigh: 300, bitsPerSample: 8, samplesPerPixel: 4,
                                                       hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            NSGraphicsContext.saveGraphicsState()
            defer { NSGraphicsContext.restoreGraphicsState() }
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
            NSColor(srgbRed: 0.5, green: 0.5, blue: 0.5, alpha: 1).setFill()
            NSRect(x: 0, y: 0, width: 400, height: 300).fill()
            draw()
            return bitmap
        }
        func fill(_ white: CGFloat, _ rect: NSRect) {
            NSColor(srgbRed: white, green: white, blue: white, alpha: 1).setFill()
            rect.fill()
        }
        #expect(try WindowSnapshot.isBlank(picture {}))
        #expect(try WindowSnapshot.isBlank(picture { fill(0.42, NSRect(x: 100, y: 100, width: 200, height: 100)) }))
        #expect(try !WindowSnapshot.isBlank(picture {
            fill(0.88, NSRect(x: 100, y: 100, width: 200, height: 100))
            fill(0.1, NSRect(x: 140, y: 140, width: 80, height: 12))
        }))
    }

    @Test("界面预览的底板:渐变铺到上下边,不留空带", arguments: [ColorScheme.light, .dark])
    func deskReachesEdges(scheme: ColorScheme) throws {
        let size = CGSize(width: 400, height: 242)
        let desk = DeskBackdrop(scheme: scheme) { Color.clear.frame(width: 100, height: 40) }
        // 中间偏右的一条:避开圆角与两团柔光,只剩渐变
        func color(at y: CGFloat) throws -> OffscreenInk.Pixel {
            try OffscreenInk.of(desk, size: size, dark: scheme == .dark, in: CGRect(x: 190, y: y, width: 20, height: 8)).background
        }
        let (inside, edges) = try (color(at: 32), [color(at: 6), color(at: 228)])
        for edge in edges {
            let gap = max(abs(edge.red - inside.red), abs(edge.green - inside.green), abs(edge.blue - inside.blue))
            #expect(gap <= 12, "边上 \(edge),里面 \(inside)")
        }
    }

    @Test("状态的淡底上,主色的字在两种外观下都不低于 4.5", arguments: [false, true])
    func textOnTintsReadable(dark: Bool) throws {
        let size = CGSize(width: 60, height: 40)
        for tint in [SurfaceColors.amberTint, SurfaceColors.greenTint, SurfaceColors.blueTint, SurfaceColors.redTint] {
            let base = ZStack { SurfaceColors.Glass.opaque; tint }
            let text = try OffscreenInk.of(ZStack { base; Rectangle().fill(SurfaceColors.text).frame(width: 10, height: 10) }, size: size, dark: dark)
            #expect(text.contrast >= 4.5, "\(tint) \(text.contrast)")
        }
    }

    /// 高对比的外观造不出来(按名字建会退回普通的两种),那两档只验挑得对,没有在开着「增强对比度」的真系统上看过
    @Test("琥珀、绿、红、橙、蓝按外观挑值,「增强对比度」有自己的一档")
    func pickedByAppearance() throws {
        func resolved(_ color: Color, _ name: NSAppearance.Name) throws -> [Int] {
            var parts: [Int] = []
            try #require(NSAppearance(named: name)).performAsCurrentDrawingAppearance {
                guard let color = NSColor(color).usingColorSpace(.sRGB) else { return }
                parts = [color.redComponent, color.greenComponent, color.blueComponent].map { Int(($0 * 255).rounded()) }
            }
            return parts
        }
        #expect(try resolved(SurfaceColors.amber, .aqua) == [125, 80, 0])
        #expect(try resolved(SurfaceColors.amber, .darkAqua) == [255, 179, 64])
        #expect(try resolved(SurfaceColors.amberOnGlass, .aqua) == [125, 80, 0])
        #expect(try resolved(SurfaceColors.amberOnGlass, .darkAqua) == [255, 200, 112]) // 在前台时,原来那盏在自己的淡底上不到 3 比 1
        #expect(try resolved(SurfaceColors.green, .aqua) == [19, 100, 41])
        #expect(try resolved(SurfaceColors.red, .aqua) == [179, 19, 27])
        #expect(try resolved(SurfaceColors.orange, .aqua) == [154, 61, 0])
        #expect(try resolved(SurfaceColors.blue, .aqua) == [10, 84, 184])
        #expect(try resolved(SurfaceColors.red, .darkAqua) == [255, 92, 92]) // 系统的红在工具行的底上不到 3 比 1
        for (ours, system) in [(SurfaceColors.green, Color.green), (SurfaceColors.orange, .orange), (SurfaceColors.blue, .blue)] {
            #expect(try resolved(ours, .darkAqua) == resolved(system, .darkAqua))
        }
        let names = SurfaceColors.Variants(light: "浅", dark: "深", lightContrast: "浅,高对比", darkContrast: "深,高对比")
        #expect([.aqua, .darkAqua, .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua, nil].map(names.pick)
            == ["浅", "深", "浅,高对比", "深,高对比", "浅"])
    }
}

/// 只建窗、不上屏的面板工厂:窗口的配置是真的(留影的那一套也用它)
@MainActor
final class HiddenPanelFactory: PanelMaking {
    private(set) var window: NSWindow?

    func makePanel(request: PanelRequest, contentView: NSView) -> SurfacePaneling {
        window = RealPanelFactory().makePanel(request: request, contentView: contentView) as? NonActivatingPanel
        return Hidden()
    }

    private final class Hidden: SurfacePaneling {
        private(set) var isVisible = false
        func show() { isVisible = true }
        func setIgnoresMouseEvents(_ ignores: Bool) {}
        func orderOut() { isVisible = false }
        var onKeyboardLost: (@MainActor () -> Void)?
        func borrowKeyboard() {}
        func returnKeyboard() {}
        func fadeOut(duration: TimeInterval, then completion: @escaping @MainActor @Sendable () -> Void) {}
    }
}
