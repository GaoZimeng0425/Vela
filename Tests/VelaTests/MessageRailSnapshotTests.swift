import AgentCore
import AppKit
import StatusSurface
import Testing
import TestWaits
@testable import Session
@testable import Vela

/// 消息指示条留影:少几条、很多条、鼠标停在一条上,深浅两色。离屏画整扇窗(屏幕锁着也出得来),系统玻璃离屏画不出,
/// 垫一块纯色当窗口底。平时不跑:给了环境变量 VELA_CHAT_SHOTS(存图的目录)才跑
@MainActor
@Suite("消息指示条留影", .serialized, .windowTurn, .motionSwitch, .enabled(if: WindowSnapshot.directory != nil), .timeLimit(.minutes(5)))
struct MessageRailSnapshotTests {
    @Test("消息指示条留影", arguments: [("few", 4, false), ("many", 80, false), ("hover", 12, true)], [true, false])
    func shoot(scene: (name: String, rounds: Int, hovers: Bool), dark: Bool) async throws {
        let directory = try #require(WindowSnapshot.directory)
        try await ChatMotion.run(reduced: true) {
            try await ChatWindowApprovalProbe.run(feed: ChatWindowFixture.conversation(rounds: scene.rounds)) { probe in
                probe.window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                await probe.settles { (probe.list?.contentView.bounds.minY ?? 0) > 0 || scene.rounds <= 4 }
                try await Task.sleep(for: .milliseconds(600))
                let list = try #require(probe.list)
                // 停在中段:当前那一条不贴着列头列尾
                if scene.rounds > 4 { ScrollGlide.place(list, at: list.contentView.bounds.minY / 2) }
                let model = try #require(anchor(in: probe.window.contentView)?.model)
                if scene.hovers { model.hovered = 3 }
                try await Task.sleep(for: .milliseconds(600))
                probe.refresh()
                let file = directory.appendingPathComponent("mac-rail-\(scene.name)-\(dark ? "dark" : "light").png")
                try picture(of: probe.window, dark: dark).write(to: file)
            }
        }
    }

    private func picture(of window: NSWindow, dark: Bool) throws -> Data {
        let view = try #require(window.contentView)
        let drawn = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: drawn)
        let ground = NSImage(size: view.bounds.size, flipped: false) { rect in
            NSColor(white: dark ? 0.12 : 0.95, alpha: 1).setFill()
            rect.fill()
            return drawn.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: false, hints: nil)
        }
        let flat = try #require(ground.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:)))
        return try #require(flat.representation(using: .png, properties: [:]))
    }

    private func anchor(in view: NSView?) -> MessageRailAnchorView? {
        guard let view else { return nil }
        return (view as? MessageRailAnchorView) ?? view.subviews.lazy.compactMap { anchor(in: $0) }.first
    }
}
