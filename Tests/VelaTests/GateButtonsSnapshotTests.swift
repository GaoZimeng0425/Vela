import AppKit
import SwiftUI
import Testing
@testable import StatusSurface
@testable import Vela

/// 放行卡四个按钮与两行范围说明的上屏留影:宽 260 与 360、最长的范围文案、深浅两色(给了 VELA_CHAT_SHOTS 才跑)
@MainActor
@Suite("放行卡按钮上屏留影", .enabled(if: WindowSnapshot.directory != nil), .serialized, .windowTurn, .timeLimit(.minutes(3)))
struct GateButtonsSnapshotTests {
    /// 规则表里最长的几种合在一张卡上
    private static let conversation = "提权或改系统的命令、看不清做什么的命令、能操作别的应用的脚本、任何应用的前台操作。点「放行」:前台整场都同意,其余只这一次"
    private static let always = "命令头「git push origin」、用前台,不分应用"

    @Test("四个按钮", arguments: [false, true], [260, 360])
    func buttons(dark: Bool, width: Int) async throws {
        _ = NSApplication.shared
        let card = VStack(alignment: .leading, spacing: GateCardSize.compact.rowSpacing) {
            GateReasonText(GateReason("执行命令?它会提权、改系统\nsudo launchctl kickstart -k system/com.example.agent"), size: .compact)
            GateScopeText(conversation: Self.conversation, always: Self.always)
            GateButtons(size: .compact, shortcuts: false, deny: {}, alwaysAllow: {}, conversation: {}, approve: {})
        }
        .frame(width: CGFloat(width))
        .padding(12)
        .modifier(GlassCard(radius: DesignTokens.Radius.xl))
        let host = NSHostingView(rootView: card)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.backgroundColor = .clear
        window.isOpaque = false
        window.contentView = host
        defer { window.close() }
        try await WindowSnapshot.shoot(window, behind: "mixed", as: "gate-buttons-\(width)", dark: dark) {}
    }
}
