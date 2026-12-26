import AgentCore
import AppKit
import SessionCore
import StatusSurface
import Testing
@testable import Session
@testable import Vela

/// 对话窗口的「回到最新」(docs/design/chat-window.md「消息列表」)在真窗口里:出不出、摆在哪、点了停在哪。
/// 出不出的判定在 ChatScrollFollowTests
@MainActor
@Suite("对话窗口回到最新", .serialized, .windowTurn, .motionSwitch, .timeLimit(.minutes(3))) // 逐条跑:理由见 ChatWindowApprovalProbe
struct ChatWindowLatestTests {
    private let title = "回到最新"

    /// 等窗口停在底(刚建好时还没滚到位;可视范围刚变过的那一会儿挪动不算用户,见 ChatScrollFollow.settlingAfter)
    private func opened(_ probe: ChatWindowApprovalProbe) async throws -> NSScrollView {
        await probe.settles { (probe.list?.contentView.bounds.minY ?? 0) > 200 }
        try await Task.sleep(for: .milliseconds(500))
        return try #require(probe.list)
    }

    private func offset(_ list: NSScrollView) -> CGFloat { list.contentView.bounds.minY }

    /// 离列表自己滚得到的最末还有多远。最末的偏移随输入卡片的高低变,不能记下来以后比
    private func remaining(_ list: NSScrollView) -> CGFloat {
        (list.documentView?.frame.height ?? 0) + list.contentInsets.bottom - list.contentView.bounds.maxY
    }

    @Test("停在底时没有这一粒;往上翻出来了,在输入卡片顶边上方正中,列表不因它挪动;翻回底就收走")
    func appearsWhileAway() async throws {
        // 量位置要的是停下来的样子:过渡关掉(它靠屏幕刷新推进,屏幕睡着时停在起始的样子)
        let system = ReducedMotion.isOn
        defer { ReducedMotion.isOn = system }
        ReducedMotion.isOn = { true }
        try await ChatWindowApprovalProbe.run(feed: ChatWindowFixture.conversation(rounds: 12)) { probe in
            let list = try await opened(probe)
            let end = offset(list)
            #expect(probe.item(title) == nil)
            let height = list.frame.height

            probe.scroll(list, to: .minY)
            await probe.settles { probe.item(title) != nil }
            let pill = try #require(probe.item(title)).frame
            let top = offset(list)
            let field = try #require(ChatWindowFixture.scrollViews(in: probe.window).first { $0.view.documentView is NSTextView }).frame
            let cardTop = field.minY - ChatStyle.composerTopInset
            #expect(abs(pill.maxY - (cardTop - DesignTokens.Spacing.sm)) < 1.5, "\(pill) \(cardTop)")
            #expect(abs(pill.midX - 220) < 1, "\(pill)")
            #expect(abs(pill.height - ChatStyle.controlHeight) < 1, "\(pill)")
            #expect(list.frame.height == height)
            try await Task.sleep(for: .milliseconds(300))
            #expect(offset(list) == top, "出来之后列表不动")
            // 它以外的地方照旧点得到消息列表
            let root = try #require(probe.window.contentView?.superview)
            let beside = NSPoint(x: pill.minX - 20, y: probe.window.frame.height - pill.midY)
            #expect(root.hitTest(beside)?.isDescendant(of: list) == true)

            probe.scroll(list, to: .maxY)
            await probe.settles { probe.item(title) == nil }
            #expect(abs(offset(list) - end) < 2)
        }
    }

    @Test("点它:回到最末、收走,之后新回复来了接着跟;草稿还在,焦点还在输入框")
    func pressingReturnsToEnd() async throws {
        let script = try LatestScript(rounds: 12)
        try await ChatWindowApprovalProbe.run(feed: script.feed) { probe in
            let list = try await opened(probe)
            let end = offset(list)
            let input = try #require(probe.inputView)
            probe.window.makeFirstResponder(input)
            probe.controller.input.draft = "写到一半"
            probe.scroll(list, to: .minY)
            try await probe.clickWhenReady(title)
            await probe.settles { probe.item(title) == nil && abs(remaining(list)) < 2 }
            #expect(probe.controller.input.draft == "写到一半")
            #expect(probe.window.firstResponder === input)

            try await Task.sleep(for: .milliseconds(500))
            try script.reply("又来一条。\n\n第二段。\n\n第三段。")
            await probe.settles { offset(list) > end + 20 && abs(remaining(list)) < 2 }
            #expect(probe.item(title) == nil)
        }
    }

    @Test("审批卡盖着时,这一粒在审批卡上方")
    func sitsAboveApprovalCover() async throws {
        let system = ReducedMotion.isOn
        defer { ReducedMotion.isOn = system }
        ReducedMotion.isOn = { true }
        try await ChatWindowApprovalProbe.run(feed: ChatWindowFixture.conversation(rounds: 12)) { probe in
            let list = try await opened(probe)
            await probe.ask("t1", "执行命令?\n" + (1...12).map { "echo \($0)" }.joined(separator: "\n"))
            await probe.settles { probe.cover != nil }
            try await Task.sleep(for: .milliseconds(500))
            probe.scroll(list, to: .minY)
            await probe.settles { probe.item(title) != nil && probe.cover != nil }
            let pill = try #require(probe.item(title)).frame
            let cover = try #require(probe.cover)
            #expect(abs(pill.maxY - (cover.minY - DesignTokens.Spacing.sm)) < 1.5, "\(pill) \(cover)")
        }
    }

    @Test("审批卡长到窗口顶、上面放不下这一粒时不出:免得压在顶栏上;答完就出来")
    func hiddenWithoutRoomAboveCover() async throws {
        try await ChatWindowApprovalProbe.run(feed: ChatWindowFixture.conversation(rounds: 12),
                                              size: NSSize(width: 360, height: 392)) { probe in
            let list = try await opened(probe)
            await probe.ask("t1", "执行命令?\n" + (1...40).map { "echo \($0)" }.joined(separator: "\n"))
            await probe.settles { probe.cover != nil }
            try await Task.sleep(for: .milliseconds(500))
            probe.scroll(list, to: .minY)
            try await Task.sleep(for: .milliseconds(500))
            probe.refresh()
            #expect(probe.item(title) == nil, "\(String(describing: probe.item(title))) \(String(describing: probe.cover))")
            #expect(remaining(list) > ChatScrollFollow.latestGap, "确实翻走了,不是因为还停在底才没有")

            try await probe.clickWhenReady("拒绝")
            await probe.settles { probe.cover == nil && probe.item(title) != nil }
        }
    }
}

/// 一场还能接着回话的会话
@MainActor
private final class LatestScript {
    let feed = ChatFeed()
    private let store = SessionStore()
    private let session: SessionLog

    init(rounds: Int) throws {
        let registry = SessionProjectionRegistry(store: store)
        let inbox = try registry.register(InboxProjection())
        let chat = try registry.register(ChatProjection())
        session = try store.create("latest-\(UUID().uuidString.prefix(8))")
        for index in 0..<rounds {
            let body = EventInputLabel.render(source: .text, title: "u\(index)",
                                              body: PointingMessage.render(transcript: "第 \(index) 句:整理一下周报", pointed: []))
            try session.append(.userMessage(UserMessage(id: "u\(index)", content: [.text(TextBlock(text: body))], source: .user)),
                               surfaceOp: .append)
            try reply("整理好了,一共三条:进度、风险、下周安排。第 \(index) 版放在桌面上。")
        }
        try feed.follow(session, chat: chat, inbox: inbox, registry: registry)
    }

    func reply(_ text: String) throws {
        let message = SessionCore.AssistantMessage(id: "r\(session.seq.value)", content: [.text(TextBlock(text: text))],
                                                   source: ModelMessageSource(provider: "p", model: "m"))
        try session.append(.assistantMessage(AssistantMessageData(turn: 1, step: 1, message: message, stream: [])), surfaceOp: .append)
    }
}
