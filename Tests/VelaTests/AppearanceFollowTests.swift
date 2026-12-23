import AgentCore
import AppKit
import SwiftUI
import Testing
@testable import Session
@testable import StatusSurface
@testable import Vela

/// 五类窗口都跟着系统的深浅色走,开着的时候切换也当场跟着变(苹果规范 dark-mode.md)。
/// 切的是测试进程自己的应用外观,不动用户的系统设置;从切换到换回来不让出主线程,同一个进程里别的测试看不到
@MainActor
@Suite("Appearance 跟随系统深浅色", .serialized, .timeLimit(.minutes(2)))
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
        #expect(looks[0].background.luminance > 0.6 && looks[1].background.luminance < 0.05, "\(looks.map(\.background))", sourceLocation: sourceLocation)
        #expect(looks.allSatisfy { $0.contrast >= 4.5 }, "\(looks.map(\.contrast))", sourceLocation: sourceLocation)
        #expect(looks[2].background == looks[0].background && looks[2].contrast == looks[0].contrast, sourceLocation: sourceLocation)
    }

    @Test("对话窗口:顶栏与消息")
    func chat() async throws {
        let feed = try ChatWindowFixture.conversation(rounds: 2)
        try await ChatWindowFixture.withWindow(feed: feed, size: NSSize(width: 440, height: 580)) { _, window in
            try expectFollows(window, in: CGRect(x: 60, y: 14, width: 100, height: 26)) // 标题
            try expectFollows(window, in: CGRect(x: 80, y: 95, width: 320, height: 34)) // 用户的气泡
            try expectFollows(window, in: CGRect(x: 30, y: 155, width: 320, height: 38)) // 助手的气泡
        }
    }

    @Test("任务小窗")
    func taskWindow() throws {
        _ = NSApplication.shared
        let suite = "vela.tests.appearance.\(UUID().uuidString)"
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
        controller.onGateAlways = GateAlwaysOption(scope: "命令头「git status」") {}
        controller.show(.executing(label: "执行命令?\ngit status -s", awaitingApproval: true))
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

    @Test("琥珀与放行卡的淡底:图标在两种外观的淡底上都不低于 3 比 1,字不低于 4.5", arguments: [false, true])
    func gateColorsReadable(dark: Bool) throws {
        let size = CGSize(width: 60, height: 40)
        for tint in [SurfaceColors.amberTint, SurfaceColors.greenTint, SurfaceColors.blueTint, SurfaceColors.redTint] {
            let base = ZStack { SurfaceColors.Glass.opaque; tint }
            let text = try OffscreenInk.of(ZStack { base; Rectangle().fill(SurfaceColors.text).frame(width: 10, height: 10) }, size: size, dark: dark)
            #expect(text.contrast >= 4.5, "\(tint) \(text.contrast)")
        }
        let amber = try OffscreenInk.of(
            ZStack { SurfaceColors.Glass.opaque; SurfaceColors.amberTint; Rectangle().fill(SurfaceColors.amber).frame(width: 10, height: 10) },
            size: size, dark: dark)
        #expect(amber.contrast >= 3, "\(amber.contrast)")
    }

    /// 高对比的外观造不出来(按名字建会退回普通的两种),那两档只验挑得对,没有在开着「增强对比度」的真系统上看过
    @Test("琥珀按外观挑值,「增强对比度」有自己的一档")
    func amberPicksByAppearance() throws {
        func resolved(_ name: NSAppearance.Name) throws -> [Int] {
            var parts: [Int] = []
            try #require(NSAppearance(named: name)).performAsCurrentDrawingAppearance {
                guard let color = NSColor(SurfaceColors.amber).usingColorSpace(.sRGB) else { return }
                parts = [color.redComponent, color.greenComponent, color.blueComponent].map { Int(($0 * 255).rounded()) }
            }
            return parts
        }
        #expect(try resolved(.aqua) == [125, 80, 0])
        #expect(try resolved(.darkAqua) == [255, 179, 64])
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
        func fadeOut(duration: TimeInterval, then completion: @escaping @MainActor @Sendable () -> Void) {}
    }
}
