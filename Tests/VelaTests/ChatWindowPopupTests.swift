import AgentCore
import AppKit
import Testing
import TestWaits
@testable import Session
@testable import Vela

/// 从输入卡片弹出的两种弹窗(命令弹窗、权限档下拉单)摆在哪(2026-12-23 用户定:间距、圆角一致):
/// 都浮在输入卡片顶边上方同样远的地方,左缘对齐卡片;窗口缩到最小也不出窗口,放不下就在弹窗里滚。
/// 弹窗是滚动视图,在真窗口里量它的位置
@MainActor
@Suite("对话窗口弹窗的摆法", .windowTurn, .timeLimit(.minutes(3)))
struct ChatWindowPopupTests {
    /// 输入卡片离窗口左、右、下三边的空
    private let margin: CGFloat = 12
    /// 弹窗底边与卡片顶边之间的空
    private let gap: CGFloat = 8

    private struct Placement {
        let popup: CGRect
        /// 输入卡片的顶边
        let cardTop: CGFloat
        /// 弹窗的内容比弹窗高:要滚才看得全
        let scrolls: Bool
    }

    /// 输入框在窗口里的位置
    private func inputField(in window: NSWindow) -> CGRect? {
        ChatWindowFixture.scrollViews(in: window).first { $0.view.documentView is NSTextView }?.frame
    }

    /// 先后打开两种弹窗,量它们在窗口里的位置(同一扇窗口:建窗与布局都占主线程,少建一扇是一扇)。`draftLines` 行草稿把输入卡片撑高
    private func placements(size: NSSize, draftLines: Int = 1) async throws -> (command: Placement, permission: Placement) {
        let options = PermissionOptions(state: PermissionState())
        return try await ChatWindowFixture.withWindow(feed: ChatFeed(), size: size, permissions: options) { controller, window in
            controller.input.draft = Array(repeating: "字", count: draftLines).joined(separator: "\n")
            // 草稿撑高输入框要过几拍:等它长到位(一行约 24,六行到顶一百上下)
            await settles(window) { inputField(in: window).map { $0.height > (draftLines > 1 ? 80 : 20) } ?? false }
            let before = Set(ChatWindowFixture.scrollViews(in: window).map { ObjectIdentifier($0.view) })
            @MainActor func popup() -> (view: NSScrollView, frame: CGRect)? {
                ChatWindowFixture.scrollViews(in: window).first { !before.contains(ObjectIdentifier($0.view)) }
            }
            @MainActor func measure() async throws -> Placement {
                await settles(window) { popup() != nil }
                let shown = try #require(popup())
                let field = try #require(inputField(in: window))
                return Placement(popup: shown.frame, cardTop: field.minY - ChatStyle.composerTopInset,
                                 scrolls: (shown.view.documentView?.frame.height ?? 0) > shown.frame.height + 1)
            }

            let probe = NSTextView()
            probe.string = "/"
            probe.setSelectedRange(NSRange(location: 1, length: 0))
            controller.composerMenu.textChanged(in: probe)
            let command = try await measure()
            controller.composerMenu.close()
            await settles(window) { popup() == nil }

            let open = try #require(controller.composerMenu.openPermissionMenu)
            open()
            return (command, try await measure())
        }
    }

    /// 布局一遍再看条件,直到成立(到上限记一条失败)
    private func settles(_ window: NSWindow, _ condition: @MainActor () -> Bool) async {
        _ = await TestWaits.untilOnMain(every: .milliseconds(50)) {
            window.contentView?.layoutSubtreeIfNeeded()
            return condition()
        }
    }

    @Test("两种弹窗都浮在输入卡片上方同样远,左缘对齐卡片")
    func bothFloatAboveCard() async throws {
        let size = NSSize(width: 440, height: 580)
        let (command, permission) = try await placements(size: size)
        for placement in [command, permission] {
            #expect(abs(placement.popup.minX - margin) < 0.5, "\(placement)")
            #expect(abs(placement.cardTop - placement.popup.maxY - gap) < 0.5, "\(placement)")
        }
        #expect(abs(command.popup.width - (size.width - margin * 2)) < 0.5) // 命令弹窗与卡片同宽
        #expect(abs(permission.popup.width - 296) < 0.5)
    }

    @Test("窗口缩到最小(360 见方),草稿又撑到最高:两种弹窗都在窗口里,放不下的在弹窗里滚", arguments: [1, 6])
    func fitsSmallestWindow(draftLines: Int) async throws {
        let size = NSSize(width: 360, height: 360)
        let (command, permission) = try await placements(size: size, draftLines: draftLines)
        for placement in [command, permission] {
            #expect(placement.popup.minY >= margin - 0.5, "\(placement)")
            #expect(placement.popup.minX >= margin - 0.5 && placement.popup.maxX <= size.width - margin + 0.5, "\(placement)")
            #expect(abs(placement.cardTop - placement.popup.maxY - gap) < 0.5, "\(placement)")
            #expect(placement.popup.height > 60, "\(placement)") // 至少看得见一行多
        }
        #expect(command.scrolls)
    }
}
