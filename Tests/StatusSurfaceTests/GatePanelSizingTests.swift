import Testing
import AppKit
@testable import StatusSurface

/// 真面板 + 真 SwiftUI 的尺寸回归(放行面板看不全命令、看不到按钮):
/// 1. 宿主按理想尺寸布局时长文本被压成一行加省略号;
/// 2. 面板先以「思考中」小尺寸建好,之后内容变大窗口不跟着长,按钮被裁在窗口外;
/// 3. 宿主约束钉边时 Auto Layout 与容器 setFrame 两头改窗口,由大变小后容器 bounds 与窗口对不上、内容错位。
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct GatePanelSizingTests {
    /// 真工厂外包一层,拿到产出的 NSPanel 量尺寸
    final class RecordingRealFactory: PanelMaking {
        private(set) var panel: NSPanel?

        func makePanel(request: PanelRequest, contentView: NSView) -> SurfacePaneling {
            let made = RealPanelFactory().makePanel(request: request, contentView: contentView)
            panel = made as? NSPanel
            return made
        }
    }

    private let longCommand = "find ~/Downloads -type f -mtime -7 -size +1M -print0 | xargs -0 stat -f '%z %Sm %N' "
        + "-t '%Y-%m-%d %H:%M' | sort -rn | head -20 | awk '{ printf \"%.1f MB  %s %s  \", $1/1048576, $2, $3; "
        + "for (i=4;i<=NF;i++) printf \"%s \", $i; print \"\" }'"

    /// 把主线程上已排队的界面更新做完再量,不按时长:每轮把主运行循环里现成的事做完(不阻塞)再强制布局,
    /// 直到窗口尺寸与内容理想尺寸连续两轮不变(最多 50 轮,只防死循环)
    private func settle(_ factory: RecordingRealFactory) {
        var last: (frame: NSRect, fitting: CGSize)?
        for _ in 0..<50 {
            CFRunLoopRunInMode(.defaultMode, 0, false)
            let panel = factory.panel
            panel?.contentView?.layoutSubtreeIfNeeded()
            let now = (frame: panel?.frame ?? .zero, fitting: panel?.contentView?.subviews.first?.fittingSize ?? .zero)
            if let last, last.frame == now.frame, last.fitting == now.fitting { return }
            last = now
        }
    }

    @Test func gatePanelAfterThinkingFitsWrappedCommandAndButtons() throws {
        _ = NSApplication.shared
        let factory = RecordingRealFactory()
        // 显式锚主屏:默认取鼠标所在屏,鼠标停在更宽的外接屏上时下面按主屏算的上限会对不上
        let controller = StatusPanelController(
            scheduler: ManualScheduler(), factory: factory, targetFrame: { PanelRequest.primaryScreen()?.visibleFrame })

        controller.show(.thinking(detail: ""))
        settle(factory)
        controller.show(.executing(label: "执行命令?\nls", awaitingApproval: true))
        settle(factory)
        let panel = try #require(factory.panel)
        defer { panel.orderOut(nil) }
        let twoLines = try #require(panel.contentView?.subviews.first).fittingSize

        controller.show(.executing(label: "执行命令?\n\(longCommand)", awaitingApproval: true))
        settle(factory)
        let content = try #require(panel.contentView?.subviews.first).fittingSize

        // 窗口跟上内容:按钮不被裁掉
        #expect(panel.frame.size == content)
        // 卡片底边离可用区底仍是 72(窗口底 48 + 原 24 出血):底部出血加大只下移窗口
        let visible = try #require(PanelRequest.primaryScreen()?.visibleFrame)
        #expect(panel.frame.minY + CaptionSurfaceView.bleed.bottom == visible.minY + 48 + 24)
        // 命令换行而非单行省略:单行宽远超上限,至少比「标题 + 一行命令」多出一行
        let maxWidth = ((PanelRequest.primaryScreen()?.visibleFrame.width ?? 1280) * 0.6).rounded(.down)
        #expect(content.width <= maxWidth)
        #expect(content.height > twoLines.height + 20)

        // 放行后切「执行中」(面板由大变小):窗口、容器、宿主三者尺寸一致,内容不错位裁切
        controller.show(.executing(label: "已放行,执行中…", awaitingApproval: false))
        settle(factory)
        let container = try #require(panel.contentView)
        let hosting = try #require(container.subviews.first)
        #expect(panel.frame.size == hosting.fittingSize)
        #expect(container.bounds.size == panel.contentLayoutRect.size)
        #expect(hosting.frame == container.bounds)
    }

    @Test func gatePanelWithAlwaysButtonFits() throws {
        _ = NSApplication.shared
        let factory = RecordingRealFactory()
        let controller = StatusPanelController(
            scheduler: ManualScheduler(), factory: factory, targetFrame: { PanelRequest.primaryScreen()?.visibleFrame })
        controller.onGateAlways = GateAlwaysOption(scope: "命令头「git commit」") {}
        let reason = "执行命令?\ngit commit -m \"把登录修好\""

        controller.show(.thinking(detail: ""))
        settle(factory)
        controller.show(.executing(label: reason, awaitingApproval: true))
        settle(factory)
        let panel = try #require(factory.panel)
        defer { panel.orderOut(nil) }

        // 多出来的范围说明这一行与第三个按钮都出得来,窗口跟得上内容:不被裁掉
        #expect(controller.model.alwaysOption?.scope == "命令头「git commit」")
        let content = try #require(panel.contentView?.subviews.first).fittingSize
        #expect(panel.frame.size == content)
        // 收起「始终允许」(换成说不清范围的规则):范围说明这一行跟着走,卡片矮回去
        controller.onGateAlways = nil
        controller.show(.executing(label: reason, awaitingApproval: true))
        settle(factory)
        #expect(controller.model.alwaysOption == nil)
        let plain = try #require(panel.contentView?.subviews.first).fittingSize
        #expect(panel.frame.size == plain)
        #expect(content.height > plain.height + 8)

        controller.onGateAlways = GateAlwaysOption(scope: "命令头「git commit」") {}
        controller.show(.executing(label: reason, awaitingApproval: true))
        settle(factory)
        controller.model.alwaysOption?.choose()
        #expect(!controller.model.showGateButtons)
    }
}
