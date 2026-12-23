import AgentCore
import AppKit
import Testing
import TestWaits
@testable import Vela

/// 对话窗口上屏留影(见 WindowSnapshot;给了 VELA_CHAT_SHOTS 才跑)
@MainActor
@Suite("对话窗口上屏留影", .enabled(if: WindowSnapshot.directory != nil), .serialized, .timeLimit(.minutes(2)))
struct ChatWindowSnapshotTests {
    /// `top` 停在最上面;`lines` 是一条很长的回复、每行一样的字,量过渡里各行的对比度用;其余停在中段,顶栏与输入卡片底下都压着消息
    enum Scene: String, CaseIterable { case draft, empty, top, lines, command, permission, smallCommand, smallPermission }

    @Test("留影", arguments: ["white", "black"], Scene.allCases)
    func shoot(behind: String, scene: Scene) async throws {
        let small = scene == .smallCommand || scene == .smallPermission
        let size = small ? NSSize(width: 360, height: 360) : NSSize(width: 440, height: 580)
        let feed = scene == .lines
            ? try ChatWindowFixture.conversation(rounds: 1, answer: Array(repeating: "同样的一行字,量它剩几成", count: 60).joined(separator: "  \n"))
            : try ChatWindowFixture.conversation(rounds: 16)
        try await ChatWindowFixture.withWindow(feed: feed, size: size, permissions: PermissionOptions(state: PermissionState())) { controller, window in
            defer { controller.composerMenu.close() }
            try await WindowSnapshot.shoot(window, behind: behind, as: scene.rawValue) {
                controller.input.draft = scene == .empty ? "" : "周报先别发,等我看完第二条"
                let list = try #require(list(in: window))
                // 等它先停到底,往上滚同样的一段才落在同一处:标题后面正好压着字
                #expect(await TestWaits.untilOnMain {
                    list.contentView.bounds.minY > 100 && list.contentView.bounds.maxY >= (list.documentView?.frame.height ?? 0) + list.contentInsets.bottom - 1
                })
                await WindowSnapshot.wheel(list, upTo: scene == .top ? -list.contentInsets.top : list.contentView.bounds.minY - 210)
                switch scene {
                case .command, .smallCommand:
                    let probe = NSTextView()
                    probe.string = "/"
                    probe.setSelectedRange(NSRange(location: 1, length: 0))
                    controller.composerMenu.textChanged(in: probe)
                case .permission, .smallPermission:
                    controller.composerMenu.openPermissionMenu?()
                case .draft, .empty, .top, .lines:
                    break
                }
            }
        }
    }

    private func list(in window: NSWindow) -> NSScrollView? {
        ChatWindowFixture.scrollViews(in: window).max { $0.frame.height < $1.frame.height }?.view
    }
}
