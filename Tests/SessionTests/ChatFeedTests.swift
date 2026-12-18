import Foundation
import Testing
import AgentCore
@testable import Session

/// 对话窗口的消息列表(ADR-0021):会话层只产出纯数据,渲染在组装层。
@MainActor
@Suite("ChatFeed", .timeLimit(.minutes(1)))
struct ChatFeedTests {
    private static let call = ToolCall(id: "c1", name: "open_app", args: ["name": "微信"])

    private func kinds(_ feed: ChatFeed) -> [ChatFeed.Kind] { feed.messages.map(\.kind) }

    @Test("一轮:用户话 → 流式回复草稿 → 工具行(执行中 → 成功)→ 最终回复替换草稿")
    func turnFlow() {
        let feed = ChatFeed()
        feed.startTurn("打开微信", source: .voice)
        #expect(feed.isRunning)
        feed.handle(Thinking(step: 1))
        feed.handle(TextDelta("好的,"))
        feed.handle(TextDelta("打开"))
        #expect(kinds(feed).last == .assistant("好的,打开"))
        feed.handle(appendedEvent(.assistant(AssistantMessage(text: "好的,打开微信", calls: [Self.call]))))
        feed.handle(appendedEvent(.toolResult(callID: "c1", name: "open_app", result: .success("已打开 微信"))))
        feed.handle(Thinking(step: 2))
        feed.handle(TextDelta("已"))
        feed.handle(appendedEvent(.assistant(AssistantMessage(text: "已打开微信"))))
        feed.endTurn(.done, reason: nil)
        #expect(!feed.isRunning)
        #expect(kinds(feed) == [
            .user("打开微信", .voice),
            .assistant("好的,打开微信"),
            .tool(callID: "c1", name: "open_app", summary: "微信", status: .ok("已打开 微信")),
            .assistant("已打开微信"),
        ])
    }

    @Test("只调工具不说话的回复:草稿收掉,只留工具行;观察不进列表")
    func toolOnlyReply() {
        let feed = ChatFeed()
        feed.startTurn("打开微信", source: .text)
        feed.handle(Thinking(step: 1))
        feed.handle(appendedEvent(.observation(Observation(text: "屏幕"))))
        feed.handle(appendedEvent(.assistant(AssistantMessage(text: "", calls: [Self.call]))))
        #expect(kinds(feed) == [
            .user("打开微信", .text),
            .tool(callID: "c1", name: "open_app", summary: "微信", status: .running),
        ])
    }

    @Test("结局:拒绝 / 失败 / 打断出提示行;完成、改写不额外出提示")
    func outcomes() {
        let feed = ChatFeed()
        feed.startTurn("回车", source: .voice)
        feed.endTurn(.denied, reason: "终端里按回车会执行命令")
        feed.startTurn("再试", source: .voice)
        feed.endTurn(.failed, reason: "大脑出错:超时")
        feed.startTurn("停", source: .voice)
        feed.endTurn(.interrupted, reason: nil)
        let notices = feed.messages.compactMap { if case .notice(let t) = $0.kind { return t } else { return nil } }
        #expect(notices == ["已取消:终端里按回车会执行命令", "出错:大脑出错:超时", "已打断"])
    }

    @Test("长期会话不插「新对话」分隔")
    func noChainSeparator() {
        let feed = ChatFeed()
        feed.startTurn("一", source: .voice)
        feed.endTurn(.done, reason: nil)
        feed.startTurn("二", source: .text)
        #expect(kinds(feed) == [.user("一", .voice), .user("二", .text)])
    }

    @Test("从会话日志回读:「用户说」取原话、省略占位成提示、工具与结果配对,观察跳过")
    func seedFromConversation() {
        let feed = ChatFeed()
        feed.seed(Conversation(items: [
            .user("〔更早 3 条已省略〕"),
            .user("用户说:「打开微信」\n用户指了(按先后):\n- [e1] button「x」(图钉)"),
            .observation(Observation(text: "屏幕")),
            .assistant(AssistantMessage(text: "", calls: [Self.call])),
            .toolResult(callID: "c1", name: "open_app", result: .failure("找不到应用")),
            .assistant(AssistantMessage(text: "没找到微信")),
        ]))
        #expect(kinds(feed) == [
            .notice("更早 3 条已省略"),
            .user("打开微信", .voice),
            .tool(callID: "c1", name: "open_app", summary: "微信", status: .failed("找不到应用")),
            .assistant("没找到微信"),
        ])
        #expect(!feed.isRunning)
    }

    @Test("回读多行文字消息(⇧回车换行):整段是用户原话,不当成提示行;「用户指了」段落去掉")
    func seedMultilineUserMessage() {
        let feed = ChatFeed()
        feed.seed(Conversation(items: [
            .user("用户说:「第一行\n第二行」"),
            .user("用户说:「删掉\n这个」\n用户指了(按先后):\n- [e1] button「x」(图钉)"),
        ]))
        #expect(kinds(feed) == [.user("第一行\n第二行", .voice), .user("删掉\n这个", .voice)])
    }

    @Test("压缩口追加的替换条目(瘦身短版)不上屏:消息列表是原样投影")
    func compactionEntryHidden() {
        let feed = ChatFeed()
        feed.startTurn("看日志", source: .text)
        let before = kinds(feed)
        let short = ConversationItem.toolResult(callID: "c1", name: "shell", result: .success("头…完整内容见 #3"))
        feed.handle(CompactionAppended(entry: LedgerEntry(seq: 5, kind: .item(short, .replace(firstSeq: 3, lastSeq: 3, anchorSeq: 3)))))
        #expect(kinds(feed) == before)
    }

    @Test("流式草稿有标记,完整回复到来后清掉")
    func draftMarked() {
        let feed = ChatFeed()
        feed.startTurn("hi", source: .text)
        feed.handle(Thinking(step: 1))
        feed.handle(TextDelta("你"))
        #expect(feed.draftID == feed.messages.last?.id)
        feed.handle(appendedEvent(.assistant(AssistantMessage(text: "你好"))))
        #expect(feed.draftID == nil)
    }

    @Test("插队标记:发出即上屏标「待处理」,被读走去掉;排队的开新一轮时去掉、不重复上屏;被停止的标「未处理」")
    func inputMarks() {
        let feed = ChatFeed()
        feed.startTurn("打开微信", source: .text)
        feed.addPendingInput(id: "e1", text: "顺便看消息", source: .text)
        feed.addPendingInput(id: "e2", text: "再记一条", source: .text)
        feed.addPendingInput(id: "e3", text: "算了", source: .text)
        #expect(feed.messages.compactMap(\.mark) == [.pending, .pending, .pending])
        feed.handle(InputRead(InboxMessage(id: "e1", text: "用户说:「顺便看消息」"), seq: 1))
        feed.endTurn(.stepLimit, reason: nil)
        feed.startQueuedTurn(inputIDs: ["e2"])
        #expect(feed.isRunning)
        feed.markInputsUnprocessed(["e3"])
        #expect(kinds(feed) == [
            .user("打开微信", .text), .user("顺便看消息", .text), .user("再记一条", .text), .user("算了", .text),
            .notice("到步数上限了"),
        ])
        #expect(feed.messages.map(\.mark) == [nil, nil, nil, .unprocessed, nil])
    }

    @Test("输出被截断收尾:出一条「输出被截断」")
    func truncatedNotice() {
        let feed = ChatFeed()
        feed.startTurn("整理图片", source: .text)
        feed.endTurn(.truncated, reason: nil)
        #expect(kinds(feed) == [.user("整理图片", .text), .notice("输出被截断")])
        #expect(!feed.isRunning)
    }

    @Test("原地打转收尾:出一条「原地打转,先停下了」")
    func stuckNotice() {
        let feed = ChatFeed()
        feed.startTurn("整理图片", source: .text)
        feed.endTurn(.stuck, reason: nil)
        #expect(kinds(feed) == [.user("整理图片", .text), .notice("原地打转,先停下了")])
        #expect(!feed.isRunning)
    }

    @Test("没上过屏的插话被读走:照常上屏")
    func inputReadWithoutPending() {
        let feed = ChatFeed()
        feed.handle(InputRead(InboxMessage(id: "x", text: "用户说:「别处来的」"), seq: 1))
        #expect(kinds(feed) == [.user("别处来的", .voice)])
        #expect(feed.messages.first?.mark == nil)
    }

    @Test("回读时没读到的输入接在后面,标「未处理」")
    func seedUnread() {
        let feed = ChatFeed()
        feed.seed(Conversation(items: [.user("用户说:「一」")]),
                  unread: [.init(id: "e", slot: .steer, text: "用户说:「二」", source: .text)])
        #expect(kinds(feed) == [.user("一", .voice), .user("二", .text)])
        #expect(feed.messages.map(\.mark) == [nil, .unprocessed])
    }

    @Test("提示行:外部可加(没发出去的文字消息)")
    func externalNotice() {
        let feed = ChatFeed()
        feed.addNotice("「打开微信」没发出去")
        #expect(kinds(feed) == [.notice("「打开微信」没发出去")])
    }

    @Test("回填前已上屏的待处理输入(拼账还在后台时来的)排在回填的历史之后")
    func seedKeepsEarlierAfterHistory() {
        let feed = ChatFeed()
        feed.addPendingInput(id: "e9", text: "刚说的", source: .voice)
        feed.seed(Conversation(items: [.user("用户说:「以前的」"), .assistant(AssistantMessage(text: "以前的回答", calls: []))]))
        #expect(feed.messages.map(\.kind) == [.user("以前的", .voice), .assistant("以前的回答"), .user("刚说的", .voice)])
        #expect(feed.messages.last?.mark == .pending)
        feed.startQueuedTurn(inputIDs: ["e9"])
        #expect(feed.messages.last?.mark == nil)
    }
}
