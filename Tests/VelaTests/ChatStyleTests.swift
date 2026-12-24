import AppKit
import MarkdownUI
import SwiftUI
import Testing
@testable import StatusSurface
@testable import Vela

/// 对话窗口的样式:助手回复用的 markdown 主题、卡片的玻璃底。卡底是 StatusSurface 的 `GlassCard`(全应用同一张方子),
/// 这里验它叠的那层纵深(`DESIGN.md` 的 `mac.glass-shade-*` 令牌:改文档时把玻璃染回暖色、压满或调得太轻都会红),
/// 和系统开了辅助功能的两个开关时玻璃换成不透明的
@MainActor
@Suite("对话窗口样式", .timeLimit(.minutes(1)))
struct ChatStyleTests {
    @Test("回复主题的正文不带整块底色:GitHub 主题原样带一块近黑色,放到深色卡片上就是一块黑")
    func replyTextHasNoBackground() {
        #expect(ChatStyle.replyTheme.textBackgroundColor == nil)
        #expect(Theme.gitHub.textBackgroundColor != nil) // 对照:这项检查认得出那块底色
    }

    private static let card = CGSize(width: 100, height: 100)

    @Test("深色下叠的纵深是中性的黑、上浅下深,不带一点暖色;浅色下一点不叠")
    func glassShadeIsNeutralAndDeepens() throws {
        func resolved(_ color: Color, _ name: NSAppearance.Name) throws -> NSColor {
            var found: NSColor?
            try #require(NSAppearance(named: name)).performAsCurrentDrawingAppearance { found = NSColor(color).usingColorSpace(.sRGB) }
            return try #require(found)
        }
        let top = try resolved(SurfaceColors.Glass.shadeTop, .darkAqua), bottom = try resolved(SurfaceColors.Glass.shadeBottom, .darkAqua)
        for color in [top, bottom] {
            // 分量相等(留 1/255 的换算余量)就是中性:黑没有色相
            #expect(abs(color.redComponent - color.greenComponent) <= 0.004
                && abs(color.greenComponent - color.blueComponent) <= 0.004)
        }
        #expect(bottom.alphaComponent > top.alphaComponent) // 纵深:上浅下深
        #expect(bottom.alphaComponent <= 0.6) // 压不满:桌面透得进来才是玻璃
        // 叠色不许调得太轻:白桌面上放行的 ✓ 刚过 3 比 1 就是靠这 35%(上屏量的,见 ADR-0027 第 13 节)
        #expect(top.alphaComponent > 0.34)
        #expect(try resolved(SurfaceColors.Glass.shadeTop, .aqua).alphaComponent == 0)
        #expect(try resolved(SurfaceColors.Glass.shadeBottom, .aqua).alphaComponent == 0)
    }

    /// 系统的两个开关不能替用户拨,拿环境里可写的那一份注入;真开着开关的样子没有在真系统上看过
    @Test("开了「降低透明度」或「增强对比度」:玻璃换成窗口底色,不透明,边加重,字照样读得清", arguments: [false, true], [false, true])
    func glassTurnsOpaque(dark: Bool, byContrast: Bool) throws {
        func look(on: Bool, _ content: some View, in region: CGRect? = nil) throws -> OffscreenInk {
            try OffscreenInk.of(content.environment(\._accessibilityReduceTransparency, on && !byContrast)
                .environment(\._colorSchemeContrast, on && byContrast ? .increased : .standard), size: Self.card, dark: dark, in: region)
        }
        let text = Text("放行").font(DesignTokens.Typography.body).frame(maxWidth: .infinity, maxHeight: .infinity)
        let middle = CGRect(x: 20, y: 20, width: 60, height: 60), side = CGRect(x: 0, y: 45, width: 10, height: 10)
        let window = try OffscreenInk.of(Color(nsColor: .windowBackgroundColor), size: Self.card, dark: dark).background

        let card = text.modifier(GlassCard(castsShadow: false))
        let opaque = try look(on: true, card, in: middle)
        #expect(opaque.background == window && opaque.contrast >= 4.5, "\(opaque.background) \(opaque.contrast)")
        #expect(try look(on: false, card, in: middle).background != window) // 平时是玻璃
        let edge = try look(on: true, card, in: side).contrast, thin = try look(on: false, card, in: side).contrast
        #expect(edge >= 3 && edge > thin, "加重的边 \(edge),平时的边 \(thin)")

        // 浮在上面的那一层(输入卡片、弹窗、审批卡)也换
        let raised = try look(on: true, text.modifier(RaisedGlassCard()), in: middle)
        #expect(raised.background == window && raised.contrast >= 4.5, "\(raised.background) \(raised.contrast)")
        #expect(try look(on: true, text.modifier(RaisedGlassCard()), in: side).contrast >= 3)
    }
}
