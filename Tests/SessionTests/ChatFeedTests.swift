import AgentCore
import Foundation
import SessionCore
import Testing
@testable import Session

/// 对话窗口的消息列表(ADR-0021;ADR-0033 第 11.5 节):行从会话日志的 `chat`、`inbox` 两个投影折出来,
/// 运行器不往里推;草稿、收尾提示、没发出去的话是列表自己的行。场景用 `ChatScript` 摆事件(写法同 ChatFeedFollowingTests)。
@MainActor
@Suite("ChatFeed", .timeLimit(.minutes(1)))
struct ChatFeedTests {
    // AgentCore 与 SessionCore 都有 `AssistantMessage`:这里说的是 provider 层那个(AgentCore 的)
    typealias AssistantMessage = AgentCore.AssistantMessage

    private static let call = ToolCall(id: "c1", name: "open_app", args: ["name": "微信"])

    private func kinds(_ feed: ChatFeed) -> [ChatFeed.Kind] { feed.messages.map(\.kind) }

    private func follow(_ feed: ChatFeed, _ script: ChatScript, limit: Int? = nil, dividers: Bool = true) throws {
        try feed.follow(script.session, chat: script.chatHandle, inbox: script.inboxHandle, registry: script.registry,
                        limit: limit, dividers: dividers)
    }

    @Test("一轮:用户话 → 流式回复草稿 → 工具行(执行中 → 成功)→ 最终回复落定撤草稿")
    func turnFlow() async throws {
        var script = try ChatScript()
        let feed = ChatFeed()
        try follow(feed, script)
        try script.receive(id: "e1", text: "〔语音 · e1〕\n用户说:「打开微信」")
        feed.turnBegan()
        #expect(feed.isRunning)
        try script.inbox.claim(.nextTurn, turn: 1)
        try script.record(id: "e1", text: "〔语音 · e1〕\n用户说:「打开微信」")
        feed.handle(Thinking(step: 1))
        feed.handle(TextDelta("好的,"))
        feed.handle(TextDelta("打开"))
        #expect(kinds(feed).last == .assistant("好的,打开"))
        #expect(feed.draftID == feed.messages.last?.id)

        try script.reply(AssistantMessage(text: "好的,打开微信", calls: [Self.call]))
        try script.result("已打开 微信")
        feed.handle(Thinking(step: 2))
        feed.handle(TextDelta("已"))
        try script.reply(AssistantMessage(text: "已打开微信"), step: 2)
        feed.endTurn(.done, reason: nil)
        #expect(!feed.isRunning)
        #expect(await feedSettled { kinds(feed) == [
            .user("打开微信", .voice),
            .assistant("好的,打开微信"),
            .tool(callID: "c1", name: "open_app", summary: "微信", status: .ok("已打开 微信")),
            .assistant("已打开微信"),
        ] })
        #expect(feed.draftID == nil)
    }

    @Test("只调工具不说话的回复:草稿收掉,只留工具行;观察不进列表")
    func toolOnlyReply() async throws {
        var script = try ChatScript()
        let feed = ChatFeed()
        try follow(feed, script)
        try script.receive(id: "e1", text: "〔打字 · e1〕\n用户说:「打开微信」")
        feed.turnBegan()
        try script.inbox.claim(.nextTurn, turn: 1)
        try script.record(id: "e1", text: "〔打字 · e1〕\n用户说:「打开微信」")
        feed.handle(Thinking(step: 1))
        try script.observe()
        try script.reply(AssistantMessage(text: "", calls: [Self.call]))
        #expect(await feedSettled { kinds(feed) == [
            .user("打开微信", .text),
            .tool(callID: "c1", name: "open_app", summary: "微信", status: .running),
        ] })
    }

    @Test("结局:拒绝 / 失败 / 打断出提示行;完成不额外出提示")
    func outcomes() {
        let feed = ChatFeed()
        feed.turnBegan()
        feed.endTurn(.denied, reason: "终端里按回车会执行命令")
        feed.turnBegan()
        feed.endTurn(.failed, reason: "大脑出错:超时")
        feed.turnBegan()
        feed.endTurn(.interrupted, reason: nil)
        feed.turnBegan()
        feed.endTurn(.done, reason: nil)
        let notices = feed.messages.compactMap { if case .notice(let t) = $0.kind { return t } else { return nil } }
        #expect(notices == ["已取消:终端里按回车会执行命令", "出错:大脑出错:超时", "已打断"])
    }

    @Test("长期会话不插「新对话」分隔:一场对话一条会话、轮界不出行(ADR-0033 第 11.1 节第 10 条)")
    func noChainSeparator() throws {
        var script = try ChatScript()
        try script.say("用户说:「一」")
        try script.startTurn(1)
        try script.reply(AssistantMessage(text: "答一"))
        try script.endTurn(1)
        try script.startTurn(2)
        try script.say("用户说:「二」")
        try script.reply(AssistantMessage(text: "答二"), step: 2)
        try script.endTurn(2)
        let feed = ChatFeed()
        try follow(feed, script)
        #expect(kinds(feed) == [.user("一", .voice), .assistant("答一"), .user("二", .voice), .assistant("答二")])
    }

    @Test("从会话日志回读:「用户说」取原话、省略占位成提示、工具与结果配对,观察跳过")
    func seedFromConversation() throws {
        var script = try ChatScript()
        try script.say("〔更早 3 条已省略〕")
        try script.say("用户说:「打开微信」\n用户指了(按先后):\n- [e1] button「x」(图钉)")
        try script.observe()
        try script.reply(AssistantMessage(text: "", calls: [Self.call]))
        try script.result(callID: "c1", "找不到应用", ok: false)
        try script.reply(AssistantMessage(text: "没找到微信"))
        let feed = ChatFeed()
        try follow(feed, script)
        #expect(kinds(feed) == [
            .notice("更早 3 条已省略"),
            .user("打开微信", .voice),
            .tool(callID: "c1", name: "open_app", summary: "微信", status: .failed("找不到应用")),
            .assistant("没找到微信"),
        ])
        #expect(!feed.isRunning)
    }

    @Test("回读多行文字消息(⇧回车换行):整段是用户原话,不当成提示行;「用户指了」段落去掉")
    func seedMultilineUserMessage() throws {
        var script = try ChatScript()
        try script.say("用户说:「第一行\n第二行」")
        try script.say("用户说:「删掉\n这个」\n用户指了(按先后):\n- [e1] button「x」(图钉)")
        let feed = ChatFeed()
        try follow(feed, script)
        #expect(kinds(feed) == [.user("第一行\n第二行", .voice), .user("删掉\n这个", .voice)])
    }

    @Test("压缩口追加的替换条目(瘦身短版)不上屏:消息列表是原样投影")
    func compactionEntryHidden() async throws {
        var script = try ChatScript()
        let feed = ChatFeed()
        try follow(feed, script)
        try script.receive(id: "e1", text: "〔打字 · e1〕\n用户说:「看日志」")
        try script.inbox.claim(.nextTurn, turn: 1)
        try script.record(id: "e1", text: "〔打字 · e1〕\n用户说:「看日志」")
        try script.reply(AssistantMessage(text: "", calls: [Self.call]))
        let full = try script.result(String(repeating: "长", count: 50))
        #expect(await feedSettled { feed.messages.count == 2 })
        try script.result("头…完整内容见 #\(full.seq.value)", replacing: full)
        #expect(await feedSettled { kinds(feed) == [
            .user("看日志", .text),
            .tool(callID: "c1", name: "open_app", summary: "微信", status: .ok(String(repeating: "长", count: 50))),
        ] })
    }

    @Test("流式草稿有标记,完整回复落定后清掉")
    func draftMarked() async throws {
        var script = try ChatScript()
        let feed = ChatFeed()
        try follow(feed, script)
        try script.receive(id: "e1", text: "〔打字 · e1〕\n用户说:「hi」")
        feed.turnBegan()
        try script.inbox.claim(.nextTurn, turn: 1)
        try script.record(id: "e1", text: "〔打字 · e1〕\n用户说:「hi」")
        feed.handle(Thinking(step: 1))
        feed.handle(TextDelta("你"))
        #expect(feed.draftID == feed.messages.last?.id)
        try script.reply(AssistantMessage(text: "你好"))
        #expect(await feedSettled { feed.draftID == nil })
    }

    @Test("插队标记:收下即上屏标「待处理」,被读走入账后去掉;被作废的标「未处理」;标记由收件口投影算")
    func inputMarks() async throws {
        var script = try ChatScript()
        let feed = ChatFeed()
        try follow(feed, script)
        try script.receive(id: "e1", text: "〔打字 · e1〕\n用户说:「打开微信」")
        feed.turnBegan()
        try script.receive(id: "e2", target: .nextStep, text: "〔打字 · e2〕\n用户说:「顺便看消息」")
        try script.receive(id: "e3", target: .nextStep, text: "〔打字 · e3〕\n用户说:「再记一条」")
        try script.receive(id: "e4", target: .nextStep, text: "〔打字 · e4〕\n用户说:「算了」")
        #expect(await feedSettled { feed.messages.compactMap(\.mark) == [.pending, .pending, .pending, .pending] })
        // 先作废「算了」:claim 一次读走整个插队格,作废要发生在它前面
        try script.inbox.remove(messageId: "e4")
        try script.inbox.claim(.nextTurn, turn: 1)
        try script.record(id: "e1", text: "〔打字 · e1〕\n用户说:「打开微信」")
        try script.record(id: "e2", text: "〔打字 · e2〕\n用户说:「顺便看消息」")
        feed.endTurn(.stepLimit, reason: nil)
        #expect(await feedSettled {
            kinds(feed) == [
                .user("打开微信", .text), .user("顺便看消息", .text), .user("再记一条", .text), .user("算了", .text),
                .notice("到步数上限了"),
            ]
                && feed.messages.map(\.mark) == [nil, nil, .pending, .unprocessed, nil]
        })
        #expect(feed.messages.map(\.mark) == [nil, nil, .pending, .unprocessed, nil])
    }

    @Test("输出被截断收尾:出一条「输出被截断」")
    func truncatedNotice() async throws {
        var script = try ChatScript()
        let feed = ChatFeed()
        try follow(feed, script)
        try script.receive(id: "e1", text: "〔打字 · e1〕\n用户说:「整理图片」")
        // 提示行挂在它产生时最后一条投影的行之后:先等收下的那句上屏,再收尾(真实时序也是如此)
        #expect(await feedSettled { kinds(feed) == [.user("整理图片", .text)] })
        feed.turnBegan()
        feed.endTurn(.truncated, reason: nil)
        #expect(kinds(feed) == [.user("整理图片", .text), .notice("输出被截断")])
        #expect(!feed.isRunning)
    }

    @Test("原地打转收尾:出一条「原地打转,先停下了」")
    func stuckNotice() async throws {
        var script = try ChatScript()
        let feed = ChatFeed()
        try follow(feed, script)
        try script.receive(id: "e1", text: "〔打字 · e1〕\n用户说:「整理图片」")
        #expect(await feedSettled { kinds(feed) == [.user("整理图片", .text)] })
        feed.turnBegan()
        feed.endTurn(.stuck, reason: nil)
        #expect(kinds(feed) == [.user("整理图片", .text), .notice("原地打转,先停下了")])
        #expect(!feed.isRunning)
    }

    @Test("没上过屏的插话被读走(重启前留下的、别的路径放进来的):照常上屏,不带标记")
    func inputReadWithoutPending() throws {
        var script = try ChatScript()
        try script.record(id: "x", text: "用户说:「别处来的」")
        let feed = ChatFeed()
        try follow(feed, script)
        #expect(kinds(feed) == [.user("别处来的", .voice)])
        #expect(feed.messages.first?.mark == nil)
    }

    @Test("接上对话时收件口里没读的输入接着处理(ADR-0033 第 11.1 节第 1 条):行上屏标「待处理」,不再标「未处理」")
    func seedUnread() throws {
        var script = try ChatScript()
        try script.say("用户说:「一」")
        try script.receive(id: "e", target: .nextStep, text: "〔打字 · e〕\n用户说:「二」")
        let feed = ChatFeed()
        try follow(feed, script)
        #expect(kinds(feed) == [.user("一", .voice), .user("二", .text)])
        #expect(feed.messages.map(\.mark) == [nil, .pending])
    }

    @Test("提示行:外部可加(没发出去的文字消息)")
    func externalNotice() {
        let feed = ChatFeed()
        feed.addNotice("「打开微信」没发出去")
        #expect(kinds(feed) == [.notice("「打开微信」没发出去")])
    }

    @Test("回填前已上屏的待发送输入(启动期攒着的话)排在回填的历史之后;发出去后撤下,收件口里的那条接管")
    func seedKeepsEarlierAfterHistory() async throws {
        var script = try ChatScript()
        let feed = ChatFeed()
        feed.addUnsentInput(id: "e9", text: "刚说的", source: .voice)
        try script.say("用户说:「以前的」")
        try script.reply(AssistantMessage(text: "以前的回答", calls: []))
        try follow(feed, script)
        #expect(feed.messages.map(\.kind) == [.user("以前的", .voice), .assistant("以前的回答"), .user("刚说的", .voice)])
        #expect(feed.messages.last?.mark == .unsent)

        // 接上了:入口把攒着的话交给运行器,收件口里出行,撤下「待发送」那条
        try script.receive(id: "e9", text: "〔语音 · e9〕\n用户说:「刚说的」")
        try script.inbox.claim(.nextTurn, turn: 1)
        try script.record(id: "e9", text: "〔语音 · e9〕\n用户说:「刚说的」")
        feed.removeUnsentInput(id: "e9")
        #expect(await feedSettled { feed.messages.count == 3 && feed.messages.last?.mark == nil })
        #expect(feed.messages.last?.kind == .user("刚说的", .voice))
    }
}
