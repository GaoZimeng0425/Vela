import Testing
import AppKit
@testable import StatusSurface

/// 玻璃卡摆定的回调(ADR-0019 决策 2):容器每次布局摆定报出卡的屏幕矩形与可用区域,
/// 控制器往上传、浮窗隐藏时不报。指点工具栏靠这条把自己摆在卡旁
@MainActor
struct CardLayoutCallbackTests {

    /// 宿主是左上原点(NSHostingView 同款);卡片区域按宿主坐标给
    private final class FlippedView: NSView {
        override var isFlipped: Bool { true }
    }

    /// 测试侧引用盒子(闭包往里追加,得有引用语义)
    private final class Reports {
        var entries: [(card: NSRect, visible: NSRect)] = []
    }

    // MARK: 容器:卡的屏幕矩形

    @Test func containerReportsCardScreenFrameOnLayout() {
        let window = NSWindow(
            contentRect: NSRect(x: 40, y: 60, width: 300, height: 120),
            styleMask: [.borderless], backing: .buffered, defer: false)  // 不上屏
        let container = PanelContentContainerView(frame: NSRect(x: 0, y: 0, width: 300, height: 120))
        window.contentView = container
        let hosting = FlippedView(frame: container.bounds)
        container.embed(hosting)
        hosting.frame = container.bounds
        let region = CGRect(x: 20, y: 30, width: 200, height: 60)
        container.hitRegion = { (region, 12) }
        let anchor = NSRect(x: 0, y: 0, width: 1200, height: 800)
        container.anchorFrame = anchor
        let reports = Reports()
        container.onCardLayout = { reports.entries.append(($0, $1)) }

        container.needsLayout = true
        container.layoutSubtreeIfNeeded()

        #expect(!reports.entries.isEmpty)
        // 布局把窗口吸附到锚定屏底部中央:卡在屏幕上的位置 = 窗口原点 + 宿主内偏移(左上原点折到窗口底左)
        let frame = window.frame
        let expected = NSRect(
            x: frame.minX + region.minX,
            y: frame.minY + (container.bounds.height - region.maxY),
            width: region.width, height: region.height)
        let reported = reports.entries.last!
        #expect(abs(reported.card.minX - expected.minX) < 0.001)
        #expect(abs(reported.card.minY - expected.minY) < 0.001)
        #expect(abs(reported.card.width - expected.width) < 0.001)
        #expect(abs(reported.card.height - expected.height) < 0.001)
        #expect(reported.visible == anchor)
    }

    @Test func containerWithoutWindowReportsNothing() {
        let container = PanelContentContainerView(frame: NSRect(x: 0, y: 0, width: 300, height: 120))
        let hosting = FlippedView(frame: container.bounds)
        container.embed(hosting)
        container.hitRegion = { (CGRect(x: 20, y: 30, width: 200, height: 60), 12) }
        let reports = Reports()
        container.onCardLayout = { reports.entries.append(($0, $1)) }

        container.needsLayout = true
        container.layoutSubtreeIfNeeded()

        #expect(reports.entries.isEmpty)  // 没上窗口:卡的屏幕矩形算不出
    }

    // MARK: 控制器:转发与隐藏时不用报

    @Test func controllerForwardsOnlyWhilePanelVisible() throws {
        let factory = FakePanelFactory()
        let controller = StatusPanelController(scheduler: ManualScheduler(), factory: factory)
        let reports = Reports()
        controller.onCardLayout = { reports.entries.append(($0, $1)) }

        controller.show(.dictating(partial: "位置"))
        let container = try #require(factory.contentViews[0] as? PanelContentContainerView)
        let panel = try #require(factory.panels.first)

        // 假面板自己没有真窗口:把容器挂上真窗口(不上屏),给一块已知的卡区域与锚定屏
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 160),
            styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = container
        let region = CGRect(x: 20, y: 30, width: 200, height: 60)
        container.hitRegion = { (region, 12) }
        let anchor = NSRect(x: 0, y: 0, width: 1200, height: 800)
        container.anchorFrame = anchor

        // 浮窗隐藏时不用报
        panel.isVisible = false
        container.needsLayout = true
        container.layoutSubtreeIfNeeded()
        #expect(reports.entries.isEmpty)

        // 浮窗可见:报出卡的屏幕矩形与可用区域
        panel.isVisible = true
        container.needsLayout = true
        container.layoutSubtreeIfNeeded()
        #expect(!reports.entries.isEmpty)
        let frame = window.frame
        let expected = NSRect(
            x: frame.minX + region.minX,
            y: frame.minY + (container.bounds.height - region.maxY),
            width: region.width, height: region.height)
        let reported = try #require(reports.entries.last)
        #expect(abs(reported.card.minX - expected.minX) < 0.001)
        #expect(abs(reported.card.minY - expected.minY) < 0.001)
        #expect(abs(reported.card.width - expected.width) < 0.001)
        #expect(abs(reported.card.height - expected.height) < 0.001)
        #expect(reported.visible == anchor)
    }
}
