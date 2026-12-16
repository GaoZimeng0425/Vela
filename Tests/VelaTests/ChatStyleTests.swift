import AppKit
import MarkdownUI
import StatusSurface
import SwiftUI
import Testing
@testable import Vela

/// 对话窗口的样式:助手回复用的 markdown 主题、卡片的玻璃底。卡底是 StatusSurface 的 `GlassCard`(全应用同一张方子),
/// 这里验它叠的那层纵深:`DESIGN.md` 的 `glass.shade-*` 令牌——改文档时把玻璃染回暖色、或把叠色压满,这两条会红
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

    @Test("卡底叠的纵深是中性的黑、上浅下深,不带一点暖色")
    func glassShadeIsNeutralAndDeepens() {
        let top = NSColor(DesignTokens.Colors.Glass.shadeTop).usingColorSpace(.sRGB)!
        let bottom = NSColor(DesignTokens.Colors.Glass.shadeBottom).usingColorSpace(.sRGB)!
        for color in [top, bottom] {
            // 分量相等(留 1/255 的换算余量)就是中性:黑没有色相
            #expect(abs(color.redComponent - color.greenComponent) <= 0.004
                    && abs(color.greenComponent - color.blueComponent) <= 0.004)
        }
        #expect(bottom.alphaComponent > top.alphaComponent)  // 纵深:上浅下深
        #expect(bottom.alphaComponent < 1)  // 压不满:桌面透得进来才是玻璃
        // 叠色不许调得太轻:卡是暗的,最浅处(卡顶)的字在亮的桌面上才读得清。这两个下限是离屏验得到的那一半,
        // 真正的检查还是上屏看(AGENTS.md:亮、暗两种桌面)
        #expect(top.alphaComponent >= 0.25)
        #expect(bottom.alphaComponent >= 0.5)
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
