import AppKit
import Testing
@testable import StatusSurface

/// 面板创建参数断言(工单 I6 验收:canBecomeKey == false、behavior 集合)。
/// 直接对真工厂产物断言 AppKit 层事实;假面板路径见 StatusPanelControllerTests。
@MainActor
struct RealPanelConfigurationTests {
    @Test func realPanelNeverBecomesKeyOrMain() {
        let panel = RealPanelFactory().makePanel(request: PanelRequest(), contentView: NSView(frame: .zero))
        guard let nsPanel = panel as? NSPanel else {
            Issue.record("真工厂必须产出 NSPanel(NonActivatingPanel)")
            return
        }
        // 已知坑:nonactivating 的 NSPanel canBecomeKey 默认 true —— 子类重写必须生效
        #expect(!nsPanel.canBecomeKey)
        #expect(!nsPanel.canBecomeMain)
    }

    @Test func realPanelCarriesOverlayConfiguration() {
        let request = PanelRequest()
        let panel = RealPanelFactory().makePanel(request: request, contentView: NSView(frame: .zero))
        guard let nsPanel = panel as? NSPanel else {
            Issue.record("真工厂必须产出 NSPanel(NonActivatingPanel)")
            return
        }
        #expect(nsPanel.styleMask.contains(.nonactivatingPanel))
        #expect(nsPanel.styleMask.contains(.borderless))
        #expect(nsPanel.level == .floating)
        #expect(nsPanel.collectionBehavior == [.canJoinAllSpaces, .fullScreenAuxiliary])
        #expect(!nsPanel.isOpaque)
        #expect(nsPanel.backgroundColor == .clear)
        #expect(nsPanel.ignoresMouseEvents)
        #expect(!nsPanel.isVisible) // 创建即隐藏,呈现由 phase 驱动
    }

    @Test("读屏念得出是哪扇窗,屏上不因此多出标题栏")
    func realPanelIsNamedWithoutTitleBar() throws {
        let made = RealPanelFactory().makePanel(request: PanelRequest(), contentView: NSView(frame: .zero))
        let panel = try #require(made as? NSPanel)
        #expect(panel.accessibilityTitle() == "Vela 状态")
        #expect(!panel.styleMask.contains(.titled) && panel.contentLayoutRect.size == panel.frame.size)
    }
}
