import AppKit
import MarkdownUI
import StatusSurface
import SwiftUI
import Testing
@testable import Vela

/// 对话窗口的样式:助手回复用的 markdown 主题、卡片的玻璃底
@MainActor
@Suite("对话窗口样式", .timeLimit(.minutes(1)))
struct ChatStyleTests {
    @Test("回复主题的正文不带整块底色:GitHub 主题原样带一块近黑色,放到深色卡片上就是一块黑")
    func replyTextHasNoBackground() {
        #expect(ChatStyle.replyTheme.textBackgroundColor == nil)
        #expect(Theme.gitHub.textBackgroundColor != nil)  // 对照:这项检查认得出那块底色
    }

    /// 离屏渲染一块 100×100 的图,取几个点上的颜色(0–255)。毛玻璃那一层离屏画不出模糊,只画得出它自己的底色
    private func sample<V: View>(_ view: V, at points: [(Int, Int)]) -> [(Int, Int, Int)] {
        let host = NSHostingView(rootView: view.frame(width: 100, height: 100).environment(\.colorScheme, .dark))
        host.frame = NSRect(x: 0, y: 0, width: 100, height: 100)
        host.layoutSubtreeIfNeeded()
        let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
        host.cacheDisplay(in: host.bounds, to: rep)
        return points.map { x, y in
            let color = rep.colorAt(x: Int(Double(x) / 100 * Double(rep.pixelsWide)),
                                    y: Int(Double(y) / 100 * Double(rep.pixelsHigh)))!
            return (Int(color.redComponent * 255), Int(color.greenComponent * 255), Int(color.blueComponent * 255))
        }
    }

    @Test("卡片底是中性的深灰、上浅下深,不带一点暖色(2026-12-16 前是 82% 的暖棕叠色)")
    func cardBackgroundIsNeutralGlass() {
        let colors = sample(ZStack { Color.red; ChatCardBackground() }, at: [(50, 6), (50, 50), (50, 94)])
        for (red, green, blue) in colors {
            #expect(abs(red - green) <= 1 && abs(green - blue) <= 1, "\(red),\(green),\(blue)")
            #expect(red < 90, "\(red),\(green),\(blue)")
        }
        #expect(colors[0].0 > colors[1].0 && colors[1].0 > colors[2].0, "\(colors)")  // 纵深
    }

    @Test("卡片底色不压满:压在白底上,顶上与底下都还透得过近一半——桌面透得进来才是玻璃")
    func cardShadeStaysTranslucent() {
        // 对话窗口与任务面板的卡底是 GlassCard:白底上叠它的纵深渐变(DesignTokens 的 shade-top → shade-bottom)
        let shade = LinearGradient(colors: [DesignTokens.Colors.Glass.shadeTop, DesignTokens.Colors.Glass.shadeBottom],
                                   startPoint: .top, endPoint: .bottom)
        let colors = sample(ZStack { Color.white; Rectangle().fill(shade) }, at: [(50, 4), (50, 96)])
        #expect(colors[0].0 > 170, "\(colors)")  // 实测约 184
        #expect(colors[1].0 > 110, "\(colors)")  // 实测约 115(黑 55%)
    }
}
