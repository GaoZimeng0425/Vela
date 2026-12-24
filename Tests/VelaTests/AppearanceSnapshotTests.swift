import AgentCore
import AppKit
import SwiftUI
import Testing
import TestWaits
@testable import Session
@testable import StatusSurface
@testable import Vela

/// 五类窗口深浅各一张的上屏留影(垫一张花的桌面,量它透上来多少),和玻璃上的字在四种桌面上的实测对比度(见 WindowSnapshot;给了 VELA_CHAT_SHOTS 才跑)。
/// 屏幕锁着时截不到窗口,要解锁了再跑
@MainActor
@Suite("深浅外观上屏留影", .enabled(if: WindowSnapshot.directory != nil), .serialized, .timeLimit(.minutes(5)))
struct AppearanceSnapshotTests {
    // MARK: - 量对比度

    /// 玻璃面:窗口级的玻璃卡,与浮在它上面的那一层
    enum Surface: String, CaseIterable { case card, raised }

    private static let cell: CGFloat = 28
    private static let sheet = NSSize(width: 360, height: 420)

    /// 一行样品,样样都是真的:字是实心的「█」,图标是符号,字号同界面上的。不用色块(Shape):Liquid Glass 上系统会把色块的主色压淡,
    /// 量出 1.5–2.0,同一层上真的字是 7 以上
    private struct Samples: View {
        let surface: Surface

        var body: some View {
            HStack(spacing: 0) {
                ForEach(Array(Self.all(on: surface).enumerated()), id: \.offset) { _, sample in
                    Group {
                        if sample.name.hasSuffix("图标") { Image(systemName: "square.fill") } else { Text("█") }
                    }
                    .font(DesignTokens.Typography.body).foregroundStyle(sample.ink)
                    .frame(width: AppearanceSnapshotTests.cell, height: AppearanceSnapshotTests.cell).background(sample.fill)
                }
            }
        }

        static func all(on surface: Surface) -> [(name: String, ink: AnyShapeStyle, fill: Color)] {
            let text = AnyShapeStyle(SurfaceColors.text)
            let faint = surface == .card ? AnyShapeStyle(SurfaceColors.secondaryText) : AnyShapeStyle(SurfaceColors.secondaryTextOnGlass)
            // 前四样次序固定:直接压在玻璃上、叠了一层填充,各量主文字与说明文字(输入框的占位字就是说明文字的颜色)
            let texts = [("主文字", text, Color.clear), ("说明文字", faint, .clear), ("填充上的主文字", text, SurfaceColors.fill),
                         ("填充上的说明文字", faint, SurfaceColors.fill), ("琥珀淡底上的主文字", text, SurfaceColors.amberTint)]
            let buttons = GateButton.Role.allCases.map { ("\($0.title)按钮的图标", $0.tint, $0.fill) }
            let own: [(String, AnyShapeStyle, Color)] = switch surface {
            case .card: [("用户气泡里的主文字", text, SurfaceColors.fillActive), ("步骤行打勾的图标", AnyShapeStyle(SurfaceColors.green), SurfaceColors.fill),
                         ("步骤行红叉的图标", AnyShapeStyle(SurfaceColors.red), SurfaceColors.fill), ("正在处理的图标", AnyShapeStyle(SurfaceColors.orange), .clear)]
            case .raised: [("麦克风与标准档的图标", faint, SurfaceColors.fillHover), ("自动放行档的图标", AnyShapeStyle(SurfaceColors.orangeOnGlass), SurfaceColors.fillHover),
                           ("只读规划档的图标", AnyShapeStyle(SurfaceColors.blueOnGlass), SurfaceColors.fillHover)]
            }
            return texts + buttons + own
        }
    }

    /// 一张满是样品的窗:上中下三行。花的桌面上每一处的底都不一样,三行压着红圆、白块、黑块与绿圆
    private func swatch(_ surface: Surface, behind: String, dark: Bool, frontmost: Bool) async throws -> NSBitmapImageRep {
        _ = NSApplication.shared
        let rows = VStack { Samples(surface: surface); Spacer(); Samples(surface: surface); Spacer(); Samples(surface: surface) }.padding(.vertical, 24)
            .frame(width: Self.sheet.width, height: Self.sheet.height)
        let content: AnyView = switch surface {
        case .card: AnyView(rows.modifier(GlassCard(radius: DesignTokens.Radius.window, castsShadow: false)))
        case .raised: AnyView(rows.modifier(RaisedGlassCard()).modifier(GlassCard(radius: DesignTokens.Radius.window, castsShadow: false)))
        }
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: Self.sheet), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.isOpaque = false
        window.backgroundColor = .clear
        window.contentView = NSHostingView(rootView: content)
        defer { window.close() }
        return try await WindowSnapshot.shoot(window, behind: behind, as: "swatch-\(surface.rawValue)", dark: dark, frontmost: frontmost) {}
    }

    private static let desktops = ["white", "grey", "black", "mixed"]

    /// 字不低于 4.5,图标不低于 3,没有例外;没激活与在前台两种样子都量。说明文字(输入框的占位字也是它)另要比同一种底上的主文字淡,一眼分得出主次
    @Test("玻璃上的字与图标:四种桌面上的对比度", arguments: Surface.allCases, [false, true])
    func contrastOnGlass(surface: Surface, dark: Bool) async throws {
        let samples = Samples.all(on: surface)
        for (behind, frontmost) in Self.desktops.flatMap({ [($0, false), ($0, true)] }) {
            let picture = try await swatch(surface, behind: behind, dark: dark, frontmost: frontmost)
            let look = "\(surface.rawValue)\(frontmost ? "-active" : "")|\(dark ? "深" : "浅")|\(behind)"
            for (place, top) in [("上", CGFloat(24)), ("中", (Self.sheet.height - Self.cell) / 2), ("下", Self.sheet.height - 24 - Self.cell)] {
                let ratios = try samples.indices.map { index in
                    let left = (Self.sheet.width - Self.cell * CGFloat(samples.count)) / 2 + Self.cell * CGFloat(index)
                    return try pixel(picture, left + Self.cell / 2, top + Self.cell / 2).contrast(to: pixel(picture, left + 3, top + 3))
                }
                for (name, ratio) in zip(samples.map(\.name), ratios) {
                    print("CONTRAST|\(look)|\(place)|\(name)|\(String(format: "%.2f", ratio))")
                    let floor: Double = name.hasSuffix("图标") ? 3 : 4.5
                    #expect(ratio >= floor, "\(look),\(place),\(name):\(ratio)")
                }
                for (main, faint) in [(0, 1), (2, 3)] where behind != "mixed" { // 花的桌面上相邻两格的底不一样,比不了主次
                    #expect(ratios[faint] <= ratios[main] * 0.8, "\(look) \(samples[faint].name) \(ratios[faint]),\(samples[main].name) \(ratios[main])")
                }
            }
        }
    }

    /// 输入卡片不能成为单独的一块深灰(2026-12-23 用户定):深色下它的底要比窗口的底亮一档
    @Test("深色下浮起的一层比窗口的底亮一档", arguments: [false, true])
    func raisedIsLighter(frontmost: Bool) async throws {
        for behind in Self.desktops {
            let card = try await swatch(.card, behind: behind, dark: true, frontmost: frontmost)
            let raised = try await swatch(.raised, behind: behind, dark: true, frontmost: frontmost)
            for y in [CGFloat(120), 250, 330] { // 三处都没有样品
                let (base, lifted) = try (pixel(card, 180, y), pixel(raised, 180, y))
                print("LIFT|\(frontmost ? "在前台" : "没激活")|\(behind)|\(Int(y))|\(String(format: "%.2f", lifted.contrast(to: base)))")
                #expect(lifted.luminance > base.luminance && lifted.contrast(to: base) >= 1.15, "\(behind) \(y):\(lifted) 对 \(base)")
            }
        }
    }

    /// 窗口里离左上角 (x, y) 点处的颜色
    private func pixel(_ picture: NSBitmapImageRep, _ x: CGFloat, _ y: CGFloat) throws -> OffscreenInk.Pixel {
        let color = try #require(picture.colorAt(x: Int((WindowSnapshot.margin + x) * 2), y: Int((WindowSnapshot.margin + y) * 2))?.usingColorSpace(.sRGB))
        func byte(_ part: CGFloat) -> Int { Int((part * 255).rounded()) }
        return .init(red: byte(color.redComponent), green: byte(color.greenComponent), blue: byte(color.blueComponent))
    }

    // MARK: - 五类窗口

    /// 桌面的颜色透得上来:花的桌面上,窗口里排在四分之三处的那个点起码有这么艳(0–255)。厚材质是浅色 11–16、深色 15–25,不透明的底是 0
    private func expectDesktopShows(_ picture: NSBitmapImageRep, inset: CGFloat = 12, sourceLocation: SourceLocation = #_sourceLocation) throws {
        let vivid = try WindowSnapshot.vividness(of: picture, inset: inset)
        print("VIVID|\(vivid)")
        #expect(vivid >= 28, "透上来的颜色只有 \(vivid)", sourceLocation: sourceLocation)
    }

    @Test("对话窗口:消息滚到顶栏底下,任务卡展开;审批卡盖着输入卡片", arguments: [false, true], [false, true])
    func chat(dark: Bool, asking: Bool) async throws {
        let feed = try ChatWindowFixture.conversation(rounds: 6)
        TaskStepSnapshotTests.tasks.forEach(feed.updateTask)
        feed.messages.append(.init(id: 10_000, kind: .task(taskID: "t1"), mark: nil))
        try await ChatWindowApprovalProbe.run(feed: feed, stepDetail: TaskStepSnapshotTests.detail) { probe in
            probe.window.alphaValue = 1
            probe.controller.input.draft = "周报先别发,等我看完第二条"
            try expectDesktopShows(await WindowSnapshot.shoot(probe.window, behind: "mixed", as: asking ? "chat-approval" : "chat", dark: dark) {
                try await TaskStepSnapshotTests.arrange(.cardExpanded, probe)
                if asking { await probe.ask("t1") }
            })
        }
    }

    enum Floating: String, CaseIterable { case input, approval, menu }

    @Test("对话窗口在前台的样子:输入卡片、审批卡、权限档下拉单", arguments: ["mixed", "white"], Floating.allCases)
    func frontmostChat(behind: String, floating: Floating) async throws {
        try await ChatWindowApprovalProbe.run(feed: ChatWindowFixture.conversation(rounds: 6)) { probe in
            probe.window.alphaValue = 1
            defer { probe.controller.composerMenu.close() }
            try await WindowSnapshot.shoot(probe.window, behind: behind, as: "chat-\(floating.rawValue)", frontmost: true) {
                switch floating {
                case .input: break
                case .approval: await probe.ask("t1")
                case .menu: probe.controller.composerMenu.openPermissionMenu?()
                }
            }
        }
    }

    @Test("任务面板的列表与一件任务的小窗", arguments: [false, true], [TaskPanelStyle.list, .floating])
    func taskPanel(dark: Bool, style: TaskPanelStyle) async throws {
        _ = NSApplication.shared
        let suite = "vela.tests.appearanceShots.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let feed = ChatFeed()
        TaskStepSnapshotTests.tasks.forEach(feed.updateTask)
        let panel = TaskPanelController(feed: feed, actions: ChatTaskActions(approvals: nil, stop: { _ in }, stepDetail: { _, _ in nil }), defaults: defaults)
        panel.settings.setStyle(style)
        panel.apply()
        defer { panel.settings.setOpen(false) }
        let window = try #require(style == .floating ? panel.floatingWindow("t1") : NSApp.windows.first { $0 is TaskPanelWindow && $0.isVisible })
        try expectDesktopShows(await WindowSnapshot.shoot(window, behind: "mixed", as: style == .floating ? "task-floating" : "task-list", dark: dark) {})
    }

    @Test("状态浮窗:放行卡、听写", arguments: [false, true], [false, true])
    func statusPanel(dark: Bool, gate: Bool) async throws {
        _ = NSApplication.shared
        let factory = HiddenPanelFactory()
        let controller = StatusPanelController(scheduler: MainQueueDelayScheduler(), factory: factory)
        controller.onGateAlways = GateAlwaysOption(scope: "命令头「git status」") {}
        controller.show(gate ? .executing(label: "执行命令?\ngit status -s", awaitingApproval: true) : .dictating(partial: "把昨天的周报发到群里"))
        let window = try #require(factory.window)
        defer { window.close() }
        // 浮窗每次排版都把自己吸到锚定屏的底部中央。锚到屏幕右下角的一块,和别的留影在同一处闪;停在哪由 shoot 跟过去
        let screen = try #require(NSScreen.main).visibleFrame
        let container = try #require(window.contentView as? PanelContentContainerView)
        container.anchorFrame = NSRect(x: screen.maxX - 480, y: screen.minY + 40, width: 460, height: screen.height - 40)
        container.needsLayout = true
        // 浮窗的窗口比卡大一圈(投影的出血),只量卡上那一块
        try expectDesktopShows(await WindowSnapshot.shoot(window, behind: "mixed", as: gate ? "status-gate" : "status-dictating", dark: dark) {},
                               inset: CaptionSurfaceView.bleed.bottom + 4)
    }

    @Test("指点工具栏", arguments: [false, true])
    func toolbar(dark: Bool) async throws {
        _ = NSApplication.shared
        let model = PointingToolbarModel()
        model.loaded = .lasso
        let panel = PointingToolbar.makeRealPanel(contentView: PointingToolbarHostingView(rootView: PointingToolbarView(model: model)))
        defer { panel.close() }
        try expectDesktopShows(await WindowSnapshot.shoot(panel, behind: "mixed", as: "toolbar", dark: dark) {}, inset: 4)
    }

    @Test("设置窗口:「界面预览」页,与有表单分组的「通用」页", arguments: [false, true], [SettingsPage.preview, .general])
    func settings(dark: Bool, page: SettingsPage) async throws {
        let policy = NSApplication.shared.activationPolicy()
        defer { NSApp.setActivationPolicy(policy) }
        for behind in page == .general ? ["white", "grey", "black", "mixed"] : ["mixed"] {
            let window = BarFadeSnapshotTests.settingsWindow(at: page)
            defer { window.close() }
            let name = page == .preview ? "settings" : "settings-\(page.rawValue)"
            let picture = try await WindowSnapshot.shoot(window, behind: behind, as: name, dark: dark) {
                guard page == .preview else { return }
                #expect(await TestWaits.untilOnMain { (BarFadeSnapshotTests.page(in: window)?.documentView?.frame.height ?? 0) > 1000 })
            }
            guard page == .general else { continue } // 「界面预览」页大半盖着它自己的假桌面
            if behind == "mixed" { try expectDesktopShows(picture) }
            // 分组里的一行字、分组下面的说明,各量它自己那一块的底
            for (name, row) in [("分组里的主文字", CGRect(x: 188, y: 118, width: 56, height: 20)), ("分组下的说明文字", CGRect(x: 188, y: 156, width: 184, height: 16))] {
                let ink = try OffscreenInk(picture, scale: 2, in: row.offsetBy(dx: WindowSnapshot.margin, dy: WindowSnapshot.margin))
                print("CONTRAST|settings|\(dark ? "深" : "浅")|\(behind)|\(name)|\(name)|\(String(format: "%.2f", ink.contrast))")
                #expect(ink.contrast >= 4.5, "\(name),\(behind) 桌面:\(ink.contrast)")
            }
        }
    }
}
