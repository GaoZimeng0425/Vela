import AppKit
import MarkdownUI
import SwiftUI
import Testing
@testable import StatusSurface
@testable import Vela

/// 对话窗口的样式:助手回复用的 markdown 主题、卡片的玻璃底。卡底是 StatusSurface 的 `GlassCard`(全应用同一张方子),
/// 这里验它压在系统玻璃上的那一层(`DESIGN.md` 的 `mac.glass-veil-*` 令牌:改文档时把玻璃染上颜色、压满或压得太轻都会红),
/// 和系统开了辅助功能的两个开关时玻璃换成不透明的
@MainActor
@Suite("对话窗口样式", .windowTurn, .timeLimit(.minutes(5)))
struct ChatStyleTests {
    @Test("回复主题的正文不带整块底色:GitHub 主题原样带一块近黑色,放到深色卡片上就是一块黑")
    func replyTextHasNoBackground() {
        #expect(ChatStyle.replyTheme.textBackgroundColor == nil)
        #expect(Theme.gitHub.textBackgroundColor != nil) // 对照:这项检查认得出那块底色
    }

    @Test("回复里的链接:蓝字压在玻璃上深浅两套都读得清;平时没有下划线,系统开了「不以颜色区分」才有", arguments: [false, true])
    func linksAreReadable(dark: Bool) throws {
        func ink(_ text: String, in region: CGRect, noColor: Bool = false) throws -> Double {
            let row = Vela.ChatRow(kind: .assistant(text)).environment(\._accessibilityDifferentiateWithoutColor, noColor)
                .frame(maxHeight: .infinity, alignment: .top).modifier(GlassCard(castsShadow: false))
            return try OffscreenInk.of(row, size: CGSize(width: 200, height: 60), dark: dark, in: region).contrast
        }
        let line = CGRect(x: 0, y: 0, width: 39, height: 16)
        #expect(try ink("[一一一](https://example.com)", in: line) >= 4.5)
        // 「一」只有中间一横:字的下半截有没有墨,就是有没有下划线
        let below = CGRect(x: line.minX, y: line.minY + 11, width: line.width, height: 5)
        #expect(try ink("[一一一](https://example.com)", in: below, noColor: true) >= 3)
        #expect(try ink("[一一一](https://example.com)", in: below) < 1.5)
    }

    private static let card = CGSize(width: 100, height: 100)

    @Test("压在玻璃上的那一层没有颜色:深色下是黑,浅色下是白;压得够读字,又压不满,桌面还透得上来")
    func glassVeilIsNeutral() throws {
        func resolved(_ name: NSAppearance.Name, _ veil: Color = SurfaceColors.Glass.veil) throws -> NSColor {
            var found: NSColor?
            try #require(NSAppearance(named: name)).performAsCurrentDrawingAppearance { found = NSColor(veil).usingColorSpace(.sRGB) }
            return try #require(found)
        }
        let dark = try resolved(.darkAqua), light = try resolved(.aqua)
        #expect([dark.redComponent, dark.greenComponent, dark.blueComponent] == [0, 0, 0])
        #expect([light.redComponent, light.greenComponent, light.blueComponent] == [1, 1, 1])
        // 下限是上屏量的:再轻,深色白桌面上「允许」的 ✓、浅色黑桌面上几个状态图标就不到 3 比 1(ADR-0027 第 14 节)
        #expect(0.55...0.65 ~= dark.alphaComponent && 0.45...0.55 ~= light.alphaComponent, "\(dark) \(light)")
        // 浮起的一层:浅色不压;深色只压一点,重了就成了单独的一块深灰
        let raised = try resolved(.darkAqua, SurfaceColors.Glass.raisedVeil)
        #expect([raised.redComponent, raised.greenComponent, raised.blueComponent] == [0, 0, 0] && 0.08...0.12 ~= raised.alphaComponent, "\(raised)")
        #expect(try resolved(.aqua, SurfaceColors.Glass.raisedVeil).alphaComponent == 0)
    }

    @Test("系统窗口套上 WindowGlass 就是透明的,透得出桌面;开了「降低透明度」,底换成不透明的窗口底色")
    func windowGlassClearsTheWindow() throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: Self.card), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = NSHostingView(rootView: Color.clear.modifier(WindowGlass()))
        window.contentView?.layoutSubtreeIfNeeded()
        #expect(!window.isOpaque && window.backgroundColor == .clear)
        let opaque = Color.clear.modifier(WindowGlass()).environment(\._accessibilityReduceTransparency, true)
        #expect(try OffscreenInk.of(opaque, size: Self.card, dark: false).background
            == OffscreenInk.of(Color(nsColor: .windowBackgroundColor), size: Self.card, dark: false).background)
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
