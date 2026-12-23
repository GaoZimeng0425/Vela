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

    private static let swatch = CGSize(width: 18, height: 18)
    private static let sheet = NSSize(width: 330, height: 420)

    /// 一行色块:主文字、说明文字、压在各种底上的主文字。用色块不用字:要的是颜色本身,字的边会被抗锯齿冲淡
    private struct Swatches: View {
        static let names = ["主文字", "说明文字", "用户气泡里的主文字", "助手气泡里的主文字", "琥珀淡底上的主文字", "琥珀淡底上的琥珀图标",
                            "拒绝按钮的图标", "放行按钮的图标"]

        var body: some View {
            HStack(spacing: 0) {
                cell(SurfaceColors.text, on: .clear)
                cell(SurfaceColors.secondaryText, on: .clear)
                cell(SurfaceColors.text, on: SurfaceColors.fillActive)
                cell(SurfaceColors.text, on: SurfaceColors.fill)
                cell(SurfaceColors.text, on: SurfaceColors.amberTint)
                cell(SurfaceColors.amber, on: SurfaceColors.amberTint)
                cell(GateButton.Role.deny.tint, on: GateButton.Role.deny.fill)
                cell(GateButton.Role.approve.tint, on: GateButton.Role.approve.fill)
            }
        }

        private func cell(_ color: Color, on fill: Color) -> some View {
            Rectangle().fill(color).frame(width: swatch.width, height: swatch.height)
                .frame(width: 36, height: 36).background(fill)
        }
    }

    /// 主文字在哪种外观、哪种桌面上都不低于 4.5;说明文字深色下不低于 4.5,浮起的那一层也算(输入框的占位字就在那里)。
    /// 那一层不够就把占位字提亮(ADR-0027 第 13 节),不放宽这里。
    /// 只记数的两样都在浅色下:说明文字是系统的二级色,约 3 比 1,换掉就得放弃系统色(ADR-0027 第 12 节的冲突表);
    /// 放行的绿图标是系统的绿,不到 2 比 1,意思由旁边主色的字担着
    @Test("玻璃上的字:三种桌面上的对比度", arguments: Surface.allCases, [false, true])
    func contrastOnGlass(surface: Surface, dark: Bool) async throws {
        _ = NSApplication.shared
        for behind in ["white", "grey", "black"] {
            let rows = VStack { Swatches(); Spacer(); Swatches() }.padding(.vertical, 24)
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
            for (place, top) in [("上", CGFloat(24)), ("下", Self.sheet.height - 24 - 36)] {
                for (index, name) in Swatches.names.enumerated() {
                    let left = (Self.sheet.width - 36 * CGFloat(Swatches.names.count)) / 2 + 36 * CGFloat(index)
                    let ratio = try pixel(picture, left + 18, top + 18).contrast(to: pixel(picture, left + 4, top + 4))
                    print("CONTRAST|\(surface.rawValue)|\(dark ? "深" : "浅")|\(behind)|\(place)|\(name)|\(String(format: "%.1f", ratio))")
                    let floor: Double = switch name {
                    case "说明文字" where !dark: 0
                    case "放行按钮的图标" where !dark: 0
                    default: name.hasSuffix("图标") ? 3 : 4.5
                    }
                    #expect(ratio >= floor, "\(surface) \(dark ? "深" : "浅")色,\(behind) 桌面,\(place),\(name):\(ratio)")
                }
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
