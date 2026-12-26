import AppKit
import SwiftUI
import Testing
@testable import StatusSurface
@testable import Vela

/// 放行卡三个按钮与一行范围说明的上屏留影:宽 260 与 360、最长的范围文案、深浅两色(给了 VELA_CHAT_SHOTS 才跑)
@MainActor
@Suite("放行卡按钮上屏留影", .enabled(if: WindowSnapshot.directory != nil), .serialized, .windowTurn, .timeLimit(.minutes(3)))
struct GateButtonsSnapshotTests {
    /// 几类合在一张卡上的最长范围
    private static let always = "普通命令、装软件包、跑下载来的代码、git push(不含强推、删分支)、任何应用的前台操作"

    @Test("三个按钮", arguments: [false, true], [260, 360])
    func buttons(dark: Bool, width: Int) async throws {
        _ = NSApplication.shared
        let card = VStack(alignment: .leading, spacing: GateCardSize.compact.rowSpacing) {
            GateReasonText(GateReason("执行命令?它会装软件包或跑下载来的代码\nnpm install && git push"), size: .compact)
            GateScopeText(always: Self.always)
            GateButtons(size: .compact, shortcuts: false, deny: {}, alwaysAllow: {}, approve: {})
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
