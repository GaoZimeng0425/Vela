import AgentCore
import Foundation
import SessionCore
import Testing
@testable import Session

/// 消息列表跟着投影走(ADR-0033 第 11.5 节):行、输入的标记、用量都从 `chat`、`inbox` 两个投影来,运行器不往里推;
/// 草稿、收尾提示、没发出去的话是列表自己的行。
@MainActor
@Suite("ChatFeed 跟着投影", .timeLimit(.minutes(1)))
struct ChatFeedFollowingTests {
    // AgentCore 与 SessionCore 都有 `AssistantMessage`、`TokenUsage`:这里说的是 provider 层那一对(AgentCore 的)
    typealias AssistantMessage = AgentCore.AssistantMessage
    typealias TokenUsage = AgentCore.TokenUsage

    private static let call = ToolCall(id: "c1", name: "open_app", args: ["name": "微信"])

    private func kinds(_ feed: ChatFeed) -> [ChatFeed.Kind] { feed.messages.map(\.kind) }

    private static func usage(_ input: Int) -> TokenUsage {
        TokenUsage(input: input, output: 10, cachedInput: 50, reasoningOutput: 0, total: input + 10)
    }

    private func follow(_ feed: ChatFeed, _ script: ChatScript, limit: Int? = nil, dividers: Bool = true) throws {
        try feed.follow(script.session, chat: script.chatHandle, inbox: script.inboxHandle, registry: script.registry,
                        limit: limit, dividers: dividers)
    }

    /// 等投影变更后排到主线程的那次刷新落地
    private func settled(_ condition: @MainActor () -> Bool) async -> Bool {
        for _ in 0..<2_000 {
            if condition() { return true }
            await Task.yield()
        }
        return condition()
    }

    @Test("行、标记、用量从投影来:收下出行标「待处理」→ 读走入账去标记 → 回复行与调用行 → 结果落行;一轮开合由运行器报")
    func rowsAndMarksComeFromTheProjections() async throws {
        var script = try ChatScript()
        let feed = ChatFeed()
        try follow(feed, script)
        #expect(feed.messages.isEmpty)

        try script.receive(id: "e1", text: "〔打字 · e1〕\n用户说:「打开微信」")
        #expect(await settled { feed.messages.count == 1 })
        #expect(kinds(feed) == [.user("打开微信", .text)])
        #expect(feed.messages.map(\.mark) == [.pending])
        #expect(!feed.isRunning)

        feed.turnBegan()
        #expect(feed.isRunning)
        try script.inbox.claim(.nextTurn, turn: 1)
        try script.record(id: "e1", text: "〔打字 · e1〕\n用户说:「打开微信」")
        #expect(await settled { feed.messages.first?.mark == nil })

        try script.reply(AssistantMessage(text: "好的,打开微信", calls: [Self.call]), usage: Self.usage(1000))
        #expect(await settled { feed.messages.count == 3 })
        try script.result("已打开 微信")
        #expect(await settled {
            guard feed.messages.count == 3, case .tool(_, _, _, .ok) = feed.messages[2].kind else { return false }
            return true
        })
        #expect(kinds(feed) == [
            .user("打开微信", .text),
            .assistant("好的,打开微信"),
            .tool(callID: "c1", name: "open_app", summary: "微信", status: .ok("已打开 微信")),
        ])
        #expect(feed.latestReplyUsage == Self.usage(1000))

        feed.endTurn(.done, reason: nil)
        #expect(!feed.isRunning)
    }

    @Test("被停止作废的输入:行留着,标「未处理」;之后来的话照常出行")
    func cancelledInputMarkedUnprocessed() async throws {
        var script = try ChatScript()
        let feed = ChatFeed()
        try follow(feed, script)
        try script.receive(id: "e1", text: "〔打字 · e1〕\n用户说:「算了」")
        #expect(await settled { feed.messages.first?.mark == .pending })
        try script.inbox.clear()
        #expect(await settled { feed.messages.first?.mark == .unprocessed })
        try script.receive(id: "e2", text: "〔打字 · e2〕\n用户说:「再来」")
        #expect(await settled { feed.messages.count == 2 })
        #expect(feed.messages.map(\.mark) == [.unprocessed, .pending])
    }

    @Test("回复还在流式写时插一句:插话出行标「待处理」,排在草稿上面;回复落定后草稿撤掉,插话还在原位")
    func steerDuringStreamingSitsAboveTheDraft() async throws {
        var script = try ChatScript()
        let feed = ChatFeed()
        try follow(feed, script)
        try script.receive(id: "e1", text: "〔打字 · e1〕\n用户说:「打开微信」")
        try script.inbox.claim(.nextTurn, turn: 1)
        try script.record(id: "e1", text: "〔打字 · e1〕\n用户说:「打开微信」")
        #expect(await settled { feed.messages.count == 1 && feed.messages.first?.mark == nil })

        feed.turnBegan()
        feed.handle(Thinking(step: 1))
        feed.handle(TextDelta("你"))
        #expect(kinds(feed) == [.user("打开微信", .text), .assistant("你")])
        #expect(feed.draftID == feed.messages.last?.id)

        try script.receive(id: "e2", target: .nextStep, text: "〔打字 · e2〕\n用户说:「等等」")
        #expect(await settled { feed.messages.count == 3 })
        #expect(kinds(feed) == [.user("打开微信", .text), .user("等等", .text), .assistant("你")])
        #expect(feed.messages.map(\.mark) == [nil, .pending, nil])
        #expect(feed.draftID == feed.messages.last?.id)

        try script.reply(AssistantMessage(text: "你好", calls: []))
        #expect(await settled { feed.draftID == nil })
        #expect(kinds(feed) == [.user("打开微信", .text), .user("等等", .text), .assistant("你好")])
    }

    @Test("只调工具不说话的回复:草稿收掉,调用行接在后面")
    func toolOnlyReplyDropsTheDraft() async throws {
        var script = try ChatScript()
        let feed = ChatFeed()
        try follow(feed, script)
        try script.receive(id: "e1", text: "〔语音 · e1〕\n用户说:「打开微信」")
        try script.inbox.claim(.nextTurn, turn: 1)
        try script.record(id: "e1", text: "〔语音 · e1〕\n用户说:「打开微信」")
        feed.turnBegan()
        feed.handle(TextDelta("好"))
        #expect(await settled { feed.messages.count == 2 })
        feed.handle(Thinking(step: 1))
        #expect(await settled { feed.messages.count == 1 })
        try script.observe()
        try script.reply(AssistantMessage(text: "", calls: [Self.call]))
        #expect(await settled { feed.messages.count == 2 })
        #expect(kinds(feed) == [.user("打开微信", .voice), .tool(callID: "c1", name: "open_app", summary: "微信", status: .running)])
    }

    @Test("启动回填:只显示最后几行、不出压缩的分隔行;切回旧对话:整本、带分隔行")
    func backfillLimitAndDividers() async throws {
        var script = try ChatScript()
        for number in 1...205 { try script.say("用户说:「第 \(number) 句」") }
        try script.compact(shadowing: try script.session.surface().nodes.map { script.session.snapshotEvents()[$0.value] })
        let feed = ChatFeed()
        try follow(feed, script, limit: 2, dividers: false)
        #expect(kinds(feed) == [.user("第 205 句", .voice)])

        try follow(feed, script)
        #expect(feed.messages.count == 206)
        #expect(kinds(feed).suffix(2) == [.user("第 205 句", .voice), .notice(ChatFeed.compactedDivider)])
    }

    @Test("回填前就在列表上的界面自己的行(启动期攒着的话、提示)排在回填的行之后;之后来的投影的行接在它们后面")
    func localRowsGoAfterTheBackfill() async throws {
        var script = try ChatScript()
        let feed = ChatFeed()
        feed.addUnsentInput(id: "event:1", text: "刚说的", source: .voice)
        feed.addNotice("启动中")
        try script.say("用户说:「以前的」")
        try follow(feed, script)
        #expect(kinds(feed) == [.user("以前的", .voice), .user("刚说的", .voice), .notice("启动中")])
        #expect(feed.messages.map(\.mark) == [nil, .unsent, nil])

        #expect(feed.markUnsentUnprocessed(id: "event:1"))
        #expect(feed.messages[1].mark == .unprocessed)
        feed.removeUnsentInput(id: "event:1")
        #expect(kinds(feed) == [.user("以前的", .voice), .notice("启动中")])

        try script.receive(id: "e1", text: "〔打字 · e1〕\n用户说:「现在的」")
        #expect(await settled { feed.messages.count == 3 })
        #expect(kinds(feed) == [.user("以前的", .voice), .notice("启动中"), .user("现在的", .text)])
    }

    @Test("收尾提示是列表自己的行:接在当时最后一条后面,新一轮的行排在它后面")
    func endNoticeStaysInPlace() async throws {
        var script = try ChatScript()
        let feed = ChatFeed()
        try follow(feed, script)
        try script.receive(id: "e1", text: "〔打字 · e1〕\n用户说:「一」")
        try script.inbox.claim(.nextTurn, turn: 1)
        try script.record(id: "e1", text: "〔打字 · e1〕\n用户说:「一」")
        #expect(await settled { feed.messages.count == 1 })
        feed.turnBegan()
        feed.endTurn(.stepLimit, reason: nil)
        #expect(kinds(feed) == [.user("一", .text), .notice("到步数上限了")])

        try script.receive(id: "e2", text: "〔打字 · e2〕\n用户说:「二」")
        #expect(await settled { feed.messages.count == 3 })
        #expect(kinds(feed) == [.user("一", .text), .notice("到步数上限了"), .user("二", .text)])
    }

    @Test("换一场会话:reset 清空并停跟,旧会话再变也不上屏;重新开始只留一行提示")
    func resetAndStartOver() async throws {
        var script = try ChatScript()
        let feed = ChatFeed()
        try follow(feed, script)
        try script.receive(id: "e1", text: "〔打字 · e1〕\n用户说:「一」")
        #expect(await settled { feed.messages.count == 1 })

        feed.startOver()
        #expect(kinds(feed) == [.notice("已重新开始:旧的归档,照常保留 30 天")])
        try script.receive(id: "e2", text: "〔打字 · e2〕\n用户说:「二」")
        #expect(await settled { feed.messages.count == 1 })
        #expect(kinds(feed) == [.notice("已重新开始:旧的归档,照常保留 30 天")])
    }

    @Test("别的线程上改收件口,列表也跟得上")
    func changesFromAnotherThreadReachTheFeed() async throws {
        var script = try ChatScript()
        let feed = ChatFeed()
        try follow(feed, script)
        let inbox = script.inbox
        await Task.detached {
            try? inbox.append(.nextTurn, UserMessage(id: "bg", content: [.text(TextBlock(text: "用户说:「后台来的」"))], source: .user))
        }.value
        #expect(await settled { feed.messages.count == 1 })
        #expect(kinds(feed) == [.user("后台来的", .voice)])
    }
}
