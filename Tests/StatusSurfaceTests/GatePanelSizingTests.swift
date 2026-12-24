import AppKit
import SwiftUI
import Testing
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
        // 显式锚主屏:默认取鼠标所在屏;下面按主屏 visibleFrame 算的纵向位置,锚到别的屏上会对不上。
        // 宽度另外钉死在 1000:长命令折成几行只取决于它。按真实屏宽算的话,宽屏上只折成两行,
        // 比「一行命令」高出的不到 20pt,下面的断言会随机器变
        let anchor = PanelRequest.primaryScreen().map {
            NSRect(x: $0.visibleFrame.minX, y: $0.visibleFrame.minY, width: 1000, height: $0.visibleFrame.height)
        }
        let controller = StatusPanelController(
            scheduler: ManualScheduler(), factory: factory, targetFrame: { anchor })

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
        // (钉死的宽度下这条长命令折成四行;若退回单行省略,两者一样高)
        #expect(content.width <= 600) // 钉死的 1000 宽的六成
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

    /// 卡外留的空不够,投影会被窗口边切出一条直边。画一张同样留空的卡,看最外面一圈像素还剩多少影子
    @Test("投影到窗口边上已经淡没:四条边上剩下的不透明度都不到 1%")
    func shadowFadesOutBeforeWindowEdge() throws {
        let card = Color.clear.frame(width: 300, height: 60).modifier(GlassCard(radius: DesignTokens.Radius.xl)).padding(CaptionSurfaceView.bleed)
        let image = try #require(ImageRenderer(content: card.environment(\.colorScheme, .dark)).cgImage)
        let width = image.width, height = image.height
        let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                             space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let bytes = try #require(context.data).bindMemory(to: UInt8.self, capacity: width * height * 4)
        func alpha(_ x: Int, _ y: Int) -> UInt8 { bytes[(y * width + x) * 4 + 3] }
        let sides = [("上", (0..<width).map { alpha($0, 0) }), ("下", (0..<width).map { alpha($0, height - 1) }),
                     ("左", (0..<height).map { alpha(0, $0) }), ("右", (0..<height).map { alpha(width - 1, $0) })]
        for (side, edge) in sides { #expect(edge.max() ?? 255 <= 2, "\(side)边还剩 \(edge.max() ?? 255)/255") }
    }

    @Test("40 行的命令:浮窗封顶、不出屏,窗口仍与内容一样大(按钮不被裁);再长不再长高")
    func gatePanelCapsLongCommand() throws {
        _ = NSApplication.shared
        let factory = RecordingRealFactory()
        let screen = NSRect(x: 0, y: 0, width: 1000, height: 640) // 小屏:再大的命令也要整张卡放得下
        let controller = StatusPanelController(scheduler: ManualScheduler(), factory: factory, targetFrame: { screen })
        controller.onGateAlways = GateAlwaysOption(scope: "命令头「echo」") {}
        func height(lines: Int) throws -> CGFloat {
            let command = (1...lines).map { "echo 第 \($0) 行" }.joined(separator: "\n")
            controller.show(.executing(label: "执行命令?\n\(command)", awaitingApproval: true))
            settle(factory)
            let panel = try #require(factory.panel)
            let content = try #require(panel.contentView?.subviews.first).fittingSize
            #expect(panel.frame.size == content, "\(lines) 行")
            #expect(panel.frame.maxY <= screen.maxY, "\(lines) 行")
            return content.height
        }
        defer { factory.panel?.orderOut(nil) }
        let short = try height(lines: 2)
        let twenty = try height(lines: 20)
        let forty = try height(lines: 40)
        #expect(twenty > short + 100)
        #expect(forty == twenty)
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
