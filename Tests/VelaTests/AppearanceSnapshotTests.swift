import AgentCore
import AppKit
import MarkdownUI
import SwiftUI
import Testing
import TestTempRoot
import TestWaits
@testable import Session
@testable import StatusSurface
@testable import Vela

/// 五类窗口深浅各一张的上屏留影(垫一张花的桌面,量它透上来多少),和玻璃上的字在四种桌面上的实测对比度(见 WindowSnapshot;给了 VELA_CHAT_SHOTS 才跑)。
/// 屏幕锁着时截不到窗口,要解锁了再跑
@MainActor
@Suite("深浅外观上屏留影", .enabled(if: WindowSnapshot.directory != nil), .serialized, .windowTurn, .timeLimit(.minutes(5)))
struct AppearanceSnapshotTests {
    // MARK: - 量对比度

    /// 玻璃面:窗口级的玻璃卡,与浮在它上面的那一层
    enum Surface: String, CaseIterable { case card, raised }

    /// 十二格正好 324pt,左右各空 18:输入卡片与下拉单里的字离边也是这么多。再靠边就压到玻璃自己那圈光上了
    private static let cell: CGFloat = 27
    private static let perLine = 12
    private static let sheet = NSSize(width: 360, height: 420)

    /// 一格样品:字或图标压在哪几层底上(从下往上叠)。名字以「图标」结尾的画成符号,不低于 3;别的是字,不低于 4.5。
    /// `over` 是盖在字上面的那一层:悬停时、按钮「正选中着」时叠的(见 ControlStateBody)。
    /// 「悬停」开头的只量不设下限:悬停是一瞬间,指针就在那个按钮上
    private struct Sample {
        let name: String, ink: AnyShapeStyle
        var fills: [Color] = []
        var over = Color.clear
        /// 是回复里的链接:字色不看 `ink`,由回复的 markdown 主题定
        var isLink = false

        init(_ name: String, _ ink: some ShapeStyle, _ fills: Color..., over: Color = .clear, isLink: Bool = false) {
            (self.name, self.ink, self.fills, self.over, self.isLink) = (name, AnyShapeStyle(ink), fills, over, isLink)
        }

        var isIcon: Bool { name.hasSuffix("图标") }
        var floor: Double? { name.hasPrefix("悬停") ? nil : isIcon ? 3 : 4.5 }

        /// 界面上有的「什么压在哪种底上」都在这里:加一种淡底、填充底的用法就来加一格(ADR-0027 第 14 节的表照它出)。
        /// 前四样次序固定:直接压在玻璃上、叠了一层填充,各量主文字与说明文字(输入框的占位字就是说明文字的颜色)
        static func all(on surface: Surface) -> [Sample] {
            typealias Paint = SurfaceColors
            let text = Paint.text, hover = ControlState.hoverFill
            let faint = surface == .card ? AnyShapeStyle(Paint.secondaryText) : AnyShapeStyle(Paint.secondaryTextOnGlass)
            let shared: [Sample] = [
                .init("主文字", text), .init("说明文字", faint), .init("填充上的主文字", text, Paint.fill), .init("填充上的说明文字", faint, Paint.fill),
                .init("琥珀淡底上的主文字", text, Paint.amberTint), .init("绿淡底上的主文字", text, Paint.greenTint),
                .init("可点的填充上的主文字", text, Paint.fillHover)
            ] + GateButton.Role.allCases.map { .init("\($0.title)按钮的图标", $0.tint, $0.fill) }
            return shared + (surface == .card ? onCard(faint, hover) : onRaised(faint, hover))
        }

        /// 只在窗口的底上有的。任务卡、气泡、表格自己先铺一层填充,里面的徽标、按钮、代码再叠一层
        private static func onCard(_ faint: AnyShapeStyle, _ hover: Color) -> [Sample] {
            typealias Paint = SurfaceColors
            let text = Paint.text, always = GateButton.Role.alwaysAllow, approve = GateButton.Role.approve
            let detail = Paint.secondaryText.opacity(ActivityMetrics.detailOpacity)
            return [
                .init("用户气泡里的主文字", text, Paint.fillActive), .init("回复里的链接", text, isLink: true),
                .init("代码块里的关键字", Paint.Ink.red, Paint.fillHover), .init("代码块里的类型名", Paint.Ink.blue, Paint.fillHover),
                .init("代码块里的字符串", Paint.Ink.green, Paint.fillHover), .init("代码块里的数字", Paint.Ink.orange, Paint.fillHover),
                .init("代码块里的注释", faint, Paint.fillHover),
                .init("代码块里的主文字", text, Paint.fill, Paint.fillHover),
                .init("引用里行内代码的说明文字", faint, Paint.fill, Paint.fillHover), .init("表格里的主文字", text, Paint.fill, Paint.fill),
                .init("表格里行内代码的主文字", text, Paint.fill, Paint.fill, Paint.fillHover),
                .init("任务卡上琥珀淡底的主文字", text, Paint.fill, Paint.amberTint), .init("任务卡上绿淡底的主文字", text, Paint.fill, Paint.greenTint),
                .init("任务卡上蓝淡底的主文字", text, Paint.fill, Paint.blueTint), .init("任务卡上红淡底的主文字", text, Paint.fill, Paint.redTint),
                .init("工具栏装填着的主文字", text, Paint.fillActive, over: hover),
                .init("工具行里的说明", detail), .init("任务卡步骤行里的说明", detail, Paint.fill),
                .init("点开一步看到的输出", faint, Paint.fill, Paint.fill), .init("步骤行红叉的图标", Paint.red, Paint.fill),
                .init("正在处理的图标", Paint.orange), .init("在线的图标", Paint.green), .init("出错的图标", Paint.red),
                .init("声纹与星芒的图标", Paint.amber), .init("待放行徽标上举手的图标", Paint.amber, Paint.amberTint),
                .init("任务卡上始终允许按钮的图标", always.tint, Paint.fill, always.fill), .init("任务卡上放行按钮的图标", approve.tint, Paint.fill, approve.fill),
                .init("悬停:任务卡上拒绝的主文字", text, Paint.fill, Paint.fillHover, over: hover),
                .init("悬停:任务卡上始终允许的主文字", text, Paint.fill, always.fill, over: hover),
                .init("悬停:任务卡上始终允许的图标", always.tint, Paint.fill, always.fill, over: hover),
                .init("悬停:任务卡上放行的主文字", text, Paint.fill, approve.fill, over: hover),
                .init("悬停:任务卡上放行的图标", approve.tint, Paint.fill, approve.fill, over: hover),
                .init("悬停:置顶的图标", faint, over: hover), .init("悬停:工具栏的说明文字", faint, Paint.fill, over: hover)
            ]
        }

        /// 只在浮起的一层上有的。下拉单开着时,权限档的胶囊一直是「正选中着」的样子
        private static func onRaised(_ faint: AnyShapeStyle, _ hover: Color) -> [Sample] {
            typealias Paint = SurfaceColors
            let text = Paint.text, always = GateButton.Role.alwaysAllow, approve = GateButton.Role.approve
            return [
                .init("麦克风与标准档的图标", faint, Paint.fillHover), .init("自动放行档的图标", Paint.orangeOnGlass, Paint.fillHover),
                .init("只读规划档的图标", Paint.blueOnGlass, Paint.fillHover), .init("识别中的图标", faint, Paint.fillActive),
                .init("发送按钮的主文字", text, Paint.fillEmphasis),
                .init("下拉单开着,档名的主文字", text, Paint.fillHover, over: hover), .init("下拉单开着,标准档的图标", faint, Paint.fillHover, over: hover),
                .init("下拉单开着,自动放行档的图标", Paint.orangeOnGlass, Paint.fillHover, over: hover),
                .init("下拉单开着,只读规划档的图标", Paint.blueOnGlass, Paint.fillHover, over: hover),
                .init("悬停:拒绝的主文字", text, Paint.fillHover, over: hover),
                .init("悬停:始终允许的主文字", text, always.fill, over: hover), .init("悬停:始终允许的图标", always.tint, always.fill, over: hover),
                .init("悬停:放行的主文字", text, approve.fill, over: hover), .init("悬停:放行的图标", approve.tint, approve.fill, over: hover),
                .init("悬停:发送的主文字", text, Paint.fillEmphasis, over: hover)
            ]
        }
    }

    /// 一片样品,十二格一行。样样都是真的:字是实心的「█」,图标是符号,字号同界面上的。不用色块(Shape):Liquid Glass 上系统会把色块的主色压淡,
    /// 量出 1.5–2.0,同一层上真的字是 7 以上
    private struct Samples: View {
        let samples: [Sample]

        var body: some View {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(stride(from: 0, to: samples.count, by: perLine)), id: \.self) { start in
                    HStack(spacing: 0) {
                        ForEach(start..<min(start + perLine, samples.count), id: \.self) { cellView(samples[$0]) }
                    }
                }
            }
            .frame(width: cell * CGFloat(perLine), alignment: .leading)
        }

        private func cellView(_ sample: Sample) -> some View {
            Group {
                if sample.isLink {
                    ReplyMarkdown(text: "[█](https://example.com)").fixedSize()
                } else if sample.isIcon {
                    Image(systemName: "square.fill")
                } else {
                    Text("█")
                }
            }
            .font(DesignTokens.Typography.body).foregroundStyle(sample.ink)
            .frame(width: cell, height: cell)
            .background { ZStack { ForEach(sample.fills.indices, id: \.self) { sample.fills[$0] } } }
            .overlay(sample.over)
        }
    }

    /// 一张满是样品的窗:上中下三片。花的桌面上每一处的底都不一样,三片压着红圆、白块、黑块与绿圆
    private func swatch(_ surface: Surface, showing samples: [Sample], behind: String, dark: Bool, frontmost: Bool) async throws -> NSBitmapImageRep {
        _ = NSApplication.shared
        let rows = VStack { Samples(samples: samples); Spacer(); Samples(samples: samples); Spacer(); Samples(samples: samples) }.padding(.vertical, 24)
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
        let name = (samples.count == 1 ? "lift-" : "swatch-") + surface.rawValue
        return try await WindowSnapshot.shoot(window, behind: behind, as: name, dark: dark, frontmost: frontmost) {}
    }

    private static let desktops = ["white", "grey", "black", "mixed"]

    /// 字不低于 4.5,图标不低于 3,只有悬停不设下限;没激活与在前台两种样子都量。说明文字(输入框的占位字也是它)另要比同一种底上的主文字淡,一眼分得出主次
    @Test("玻璃上的字与图标:四种桌面上的对比度", arguments: Surface.allCases, [false, true])
    func contrastOnGlass(surface: Surface, dark: Bool) async throws {
        let samples = Sample.all(on: surface)
        let height = Self.cell * CGFloat((samples.count + Self.perLine - 1) / Self.perLine)
        for (behind, frontmost) in Self.desktops.flatMap({ [($0, false), ($0, true)] }) {
            let picture = try await swatch(surface, showing: samples, behind: behind, dark: dark, frontmost: frontmost)
            let look = "\(surface.rawValue)\(frontmost ? "-active" : "")|\(dark ? "深" : "浅")|\(behind)"
            for (place, top) in [("上", CGFloat(24)), ("中", (Self.sheet.height - height) / 2), ("下", Self.sheet.height - 24 - height)] {
                let spots = try samples.indices.map { index in
                    let left = (Self.sheet.width - Self.cell * CGFloat(Self.perLine)) / 2 + Self.cell * CGFloat(index % Self.perLine)
                    let y = top + Self.cell * CGFloat(index / Self.perLine)
                    return try (ink: pixel(picture, left + Self.cell / 2, y + Self.cell / 2), base: pixel(picture, left + 3, y + 3))
                }
                for (sample, spot) in zip(samples, spots) {
                    let ratio = spot.ink.contrast(to: spot.base)
                    print("CONTRAST|\(look)|\(place)|\(sample.name)|\(String(format: "%.2f", ratio))")
                    if let floor = sample.floor { #expect(ratio >= floor, "\(look),\(place),\(sample.name):\(ratio)") }
                }
                for (main, faint) in [(0, 1), (2, 3)] { // 两样的墨色都对着说明文字那一格的底比:挨着的两格,底也不一样亮
                    let (faded, full) = (spots[faint].ink.contrast(to: spots[faint].base), spots[main].ink.contrast(to: spots[faint].base))
                    #expect(faded <= full * 0.8, "\(look),\(place),\(samples[faint].name) \(faded),\(samples[main].name) \(full)")
                }
            }
        }
    }

    /// 输入卡片不能成为单独的一块深灰(2026-12-23 用户定):深色下它的底要比窗口的底亮一档
    @Test("深色下浮起的一层比窗口的底亮一档", arguments: [false, true])
    func raisedIsLighter(frontmost: Bool) async throws {
        let mark = [Sample("主文字", SurfaceColors.text)] // 一个字都没有,会当成窗口没拍进来
        for behind in Self.desktops {
            let card = try await swatch(.card, showing: mark, behind: behind, dark: true, frontmost: frontmost)
            let raised = try await swatch(.raised, showing: mark, behind: behind, dark: true, frontmost: frontmost)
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
        let suite = TestTempRoot.suiteName("appearanceShots")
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
        controller.gateChoices = GateChoices(deny: {}, always: GateAlwaysOption(scope: "普通命令") {}, approve: {})
        controller.show(gate ? .awaitingApproval(.one(reason: "执行命令?\ngit status -s")) : .dictating(partial: "把昨天的周报发到群里"))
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
