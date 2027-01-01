import AppKit
import Testing
import TestWaits
@testable import Session
@testable import Vela

/// 消息下面的时间上屏留影(见 WindowSnapshot;给了 VELA_CHAT_SHOTS 才跑)
@MainActor
@Suite("消息时间上屏留影", .enabled(if: WindowSnapshot.directory != nil), .serialized, .windowTurn, .timeLimit(.minutes(5)))
struct MessageTimeSnapshotTests {
    /// 昨天打字问的一句;今天定时叫起来的一轮;语音说的一句,正在跑:先说一句、跑两步,又插进来一句还没读
    static func feed() throws -> ChatFeed {
        let today = Calendar.current.startOfDay(for: .now)
        func at(_ hour: Double, _ minute: Double, daysAgo: Double = 0) -> Date { today.addingTimeInterval((hour * 60 + minute) * 60 - daysAgo * 86_400) }
        let rows: [(ChatFeed.Kind, Date)] = [
            (.user("下周的安排先列个草稿", .text), at(21, 8, daysAgo: 1)),
            (.assistant("列好了,放在备忘录里。"), at(21, 9, daysAgo: 1)),
            (.eventLabel("每天 9 点看日程", .schedule), at(9, 0)),
            (.assistant("今天有两场会:10 点周会,15 点评审。"), at(9, 0)),
            (.user("把上周会议的结论记下来", .voice), at(14, 32)),
            (.assistant("先翻一下上周的记录。"), at(14, 32)),
            (.tool(callID: "a", name: MainAgentTools.searchToolName, summary: "上周会议的结论", status: .ok("3 条")), at(14, 32)),
            (.assistant("找到两条,正在记。"), at(14, 33)),
            (.tool(callID: "b", name: MainAgentTools.memoryToolName, summary: "先修稳定性,再加功能", status: .running), at(14, 33)),
            (.user("顺便周五提醒我发周报", .voice), at(14, 33)),
        ]
        let feed = ChatFeed()
        feed.turnBegan()
        feed.messages = rows.enumerated().map { index, row in
            .init(id: index + 1, kind: row.0, mark: index == rows.count - 1 ? .pending : nil, time: row.1)
        }
        return feed
    }

    @Test("对话窗口", arguments: [false, true])
    func shootChat(dark: Bool) async throws {
        try await ChatWindowApprovalProbe.run(feed: try Self.feed(), size: NSSize(width: 440, height: 780)) { probe in
            probe.window.alphaValue = 1
            try await WindowSnapshot.shoot(probe.window, behind: dark ? "black" : "white", as: "messageTime", dark: dark) {
                await probe.settles { probe.frame(containing: "顺便周五提醒我发周报") != nil }
            }
        }
    }

    @Test("界面预览里的消息样例与工具组样例")
    func shootPreview() async throws {
        let policy = NSApplication.shared.activationPolicy()
        defer { NSApp.setActivationPolicy(policy) } // 设置窗口一出来就把应用切成普通应用
        let window = BarFadeSnapshotTests.settingsWindow()
        defer { window.close() }
        window.setContentSize(NSSize(width: 860, height: min(960, (NSScreen.main?.visibleFrame.height ?? 900) - 80)))
        for (section, name) in [("消息气泡", "preview-messages"), ("工具组", "preview-toolGroup")] {
            try await WindowSnapshot.shoot(window, behind: "black", as: name) {
                #expect(await TestWaits.untilOnMain { (BarFadeSnapshotTests.page(in: window)?.documentView?.frame.height ?? 0) > 1000 })
                let page = try #require(BarFadeSnapshotTests.page(in: window))
                let title = try await ChatWindowApprovalProbe.reading { try await TaskCardAccessibilityTests.item(window) { $0 == section } }
                page.contentView.scroll(to: NSPoint(x: 0, y: page.contentView.bounds.minY + title.frame.minY - page.contentInsets.top - 40))
                page.reflectScrolledClipView(page.contentView)
            }
        }
    }
}
