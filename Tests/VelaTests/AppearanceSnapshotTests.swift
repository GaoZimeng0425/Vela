import AgentCore
import AppKit
import SwiftUI
import Testing
import TestWaits
@testable import Session
@testable import StatusSurface
@testable import Vela

/// 五类窗口深浅各一张的上屏留影,和玻璃上的字在三种桌面上的实测对比度(见 WindowSnapshot;给了 VELA_CHAT_SHOTS 才跑)。
/// 屏幕锁着时截不到窗口,要解锁了再跑
@MainActor
@Suite("深浅外观上屏留影", .enabled(if: WindowSnapshot.directory != nil), .serialized, .timeLimit(.minutes(5)))
struct AppearanceSnapshotTests {
    // MARK: - 量对比度

    /// 玻璃面:窗口级的玻璃卡,与浮在它上面的那一层
    enum Surface: String, CaseIterable { case card, raised }

    private static let cell: CGFloat = 36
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
            // 浮起的那一层上,比主色淡的字只有输入框的占位字
            let faint = surface == .card ? ("说明文字", AnyShapeStyle(SurfaceColors.secondaryText), Color.clear)
                : ("占位字", AnyShapeStyle(SurfaceColors.placeholder), Color.clear)
            let buttons = GateButton.Role.allCases.map { ("\($0.title)按钮的图标", $0.tint, $0.fill) }
            return [("主文字", text, .clear), faint, ("用户气泡里的主文字", text, SurfaceColors.fillActive), ("助手气泡里的主文字", text, SurfaceColors.fill),
                    ("琥珀淡底上的主文字", text, SurfaceColors.amberTint)] + buttons
                + [("步骤行打勾的图标", AnyShapeStyle(SurfaceColors.green), SurfaceColors.fill)]
        }
    }

    /// 字不低于 4.5,图标不低于 3。只记数的只有一样:浅色下窗口卡面上的说明文字,是系统的二级色,约 3 比 1,换掉就得放弃系统色
    /// (ADR-0027 第 12 节的冲突表)。占位字另要比打进去的字淡,一眼分得出是占位
    @Test("玻璃上的字与图标:三种桌面上的对比度", arguments: Surface.allCases, [false, true])
    func contrastOnGlass(surface: Surface, dark: Bool) async throws {
        _ = NSApplication.shared
        let samples = Samples.all(on: surface)
        for behind in ["white", "grey", "black"] {
            let rows = VStack { Samples(surface: surface); Spacer(); Samples(surface: surface) }.padding(.vertical, 24)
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
            let picture = try await WindowSnapshot.shoot(window, behind: behind, as: "swatch-\(surface.rawValue)", dark: dark) {}
            for (place, top) in [("上", CGFloat(24)), ("下", Self.sheet.height - 24 - Self.cell)] {
                let ratios = try samples.indices.map { index in
                    let left = (Self.sheet.width - Self.cell * CGFloat(samples.count)) / 2 + Self.cell * CGFloat(index)
                    return try pixel(picture, left + 18, top + 18).contrast(to: pixel(picture, left + 4, top + 4))
                }
                for (name, ratio) in zip(samples.map(\.name), ratios) {
                    print("CONTRAST|\(surface.rawValue)|\(dark ? "深" : "浅")|\(behind)|\(place)|\(name)|\(String(format: "%.2f", ratio))")
                    let floor: Double = name == "说明文字" && !dark ? 0 : name.hasSuffix("图标") ? 3 : 4.5
                    #expect(ratio >= floor, "\(surface) \(dark ? "深" : "浅")色,\(behind) 桌面,\(place),\(name):\(ratio)")
                }
                if surface == .raised { #expect(ratios[1] <= ratios[0] * 0.8, "占位字 \(ratios[1]),打进去的字 \(ratios[0])") }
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

    @Test("对话窗口:消息滚到顶栏底下,任务卡展开;审批卡盖着输入卡片", arguments: [false, true], [false, true])
    func chat(dark: Bool, asking: Bool) async throws {
        let feed = try ChatWindowFixture.conversation(rounds: 6)
        TaskStepSnapshotTests.tasks.forEach(feed.updateTask)
        feed.messages.append(.init(id: 10_000, kind: .task(taskID: "t1"), mark: nil))
        try await ChatWindowApprovalProbe.run(feed: feed, stepDetail: TaskStepSnapshotTests.detail) { probe in
            probe.window.alphaValue = 1
            probe.controller.input.draft = "周报先别发,等我看完第二条"
            try await WindowSnapshot.shoot(probe.window, behind: "grey", as: asking ? "chat-approval" : "chat", dark: dark) {
                try await TaskStepSnapshotTests.arrange(.cardExpanded, probe)
                if asking { await probe.ask("t1") }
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
        try await WindowSnapshot.shoot(window, behind: "grey", as: style == .floating ? "task-floating" : "task-list", dark: dark) {}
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
        container.anchorFrame = NSRect(x: screen.maxX - 480, y: screen.minY, width: 460, height: screen.height)
        container.needsLayout = true
        try await WindowSnapshot.shoot(window, behind: "grey", as: gate ? "status-gate" : "status-dictating", dark: dark) {}
    }

    @Test("指点工具栏", arguments: [false, true])
    func toolbar(dark: Bool) async throws {
        _ = NSApplication.shared
        let model = PointingToolbarModel()
        model.loaded = .lasso
        let panel = PointingToolbar.makeRealPanel(contentView: PointingToolbarHostingView(rootView: PointingToolbarView(model: model)))
        defer { panel.close() }
        try await WindowSnapshot.shoot(panel, behind: "grey", as: "toolbar", dark: dark) {}
    }

    @Test("设置窗口", arguments: [false, true])
    func settings(dark: Bool) async throws {
        let policy = NSApplication.shared.activationPolicy()
        defer { NSApp.setActivationPolicy(policy) }
        let window = BarFadeSnapshotTests.settingsWindow()
        defer { window.close() }
        try await WindowSnapshot.shoot(window, behind: "grey", as: "settings", dark: dark) {
            #expect(await TestWaits.untilOnMain { (BarFadeSnapshotTests.page(in: window)?.documentView?.frame.height ?? 0) > 1000 })
        }
    }
}
