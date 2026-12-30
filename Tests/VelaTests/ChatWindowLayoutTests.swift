import AppKit
import SessionCore
import SwiftUI
import Testing
import TestTempRoot
@testable import Session
@testable import Vela

/// 对话窗口的层叠与折叠(ADR-0021 第 8、9 条):消息列表铺满整张卡片,顶栏与输入卡片浮在它上面;消息按轮排,过程收在组头下。
/// 折叠量的是理想高度(内容不满一屏时就是内容的高度)。层叠看的是画面:把消息列表那一块离屏渲染出图
/// (不带顶栏与输入卡片,理由见 ChatWindowFixture.list)、同一次运行里两两对比——不比具体颜色(字体与系统版本会变),只比「这一带与空列表时一不一样」。
/// 消息列表跟会话投影走(ADR-0033 第 11.5 节):用户的话与回复先写进一场会话,列表跟着投影折出行;
/// 「正在跑」与提示行是列表自己的界面态,由 `turnBegan()` / `addNotice` 摆。
@MainActor
@Suite("对话窗口层叠与折叠", .windowTurn, .timeLimit(.minutes(3)))
struct ChatWindowLayoutTests {
    private let short = NSSize(width: 440, height: 580)
    private let tall = NSSize(width: 440, height: 900)

    private func makeVoice() -> ChatVoiceInput {
        let coordinator = SessionCoordinator(dictation: AgentAssemblyTests.HoldingDictation(),
                                             agent: AgentAssemblyTests.HoldingDictation())
        return ChatVoiceInput(transcriber: AgentAssemblyTests.Transcriber(""), coordinator: coordinator,
                              onText: { _ in }, onError: { _ in })
    }

    // MARK: - 摆一场会话

    /// 一场会话与要往里追加的事件(照 SessionTests 里 ChatScript 的做法)。列表跟着投影走,行全从会话折出来
    private final class Script {
        let store = SessionStore()
        let registry: SessionProjectionRegistry
        let inboxHandle: SessionProjectionHandle<InboxProjection>
        let chatHandle: SessionProjectionHandle<ChatProjection>
        let session: SessionLog
        /// 收件口(排队格):插进来、还没轮到的话行上标「待处理」
        let inbox: SessionCore.AgentInbox

        init() throws {
            registry = SessionProjectionRegistry(store: store)
            inboxHandle = try registry.register(InboxProjection())
            chatHandle = try registry.register(ChatProjection())
            session = try store.create("layout-\(UUID().uuidString.prefix(8))")
            inbox = SessionCore.AgentInbox(session: session, handle: inboxHandle)
        }

        /// 一句打字的话:按「〔打字 · …〕\n用户说:「…」」的写法直接入账(不经收件口,行上没有标记)
        func say(_ text: String) throws {
            try session.append(.userMessage(user(id: "e\(session.seq.value)", text: text)), surfaceOp: .append)
        }

        /// 一条回复:正文(可空)+ 几条调用;调用各补一条成功的结果(不放转圈的,出图要等画面停下来)
        func reply(_ text: String, calls: [ToolCallBlock] = []) throws {
            var content: [ContentBlock] = []
            if !text.isEmpty { content.append(.text(TextBlock(text: text))) }
            content += calls.map { ContentBlock.toolCall($0) }
            let message = SessionCore.AssistantMessage(id: "r\(session.seq.value)", content: content,
                                                       source: ModelMessageSource(provider: "p", model: "m"))
            try session.append(.assistantMessage(AssistantMessageData(turn: 1, step: 1, message: message, stream: [])),
                               surfaceOp: .append)
            for call in calls {
                let result = ToolResultMessage(id: "t-\(call.id)", content: [.text(TextBlock(text: ""))],
                                               source: ToolMessageSource(callId: call.id))
                try session.append(.toolResult(ToolResultData(turn: 1, step: 1, message: result)), surfaceOp: .append)
            }
        }

        /// 一条翻记录调用做完的行:名字归「查阅」组,说明照列表上一行写在参数里(说明取参数值拼接)
        func lookedUp(_ callID: String) throws {
            try reply("", calls: [ToolCallBlock(id: callID, name: "search_history", arguments: #"{"query": "查一查"}"#)])
        }

        /// 插进收件口、还没轮到的一句
        func queue(_ id: String, _ text: String) throws {
            try inbox.append(.nextTurn, user(id: id, text: text))
        }

        private func user(id: String, text: String) -> UserMessage {
            let body = EventInputLabel.render(source: .text, title: id,
                                              body: PointingMessage.render(transcript: text, pointed: []))
            return UserMessage(id: id, content: [.text(TextBlock(text: body))], source: .user)
        }
    }

    /// 跟着投影走的列表(follow 内部把整段日志同步折一遍,之后不再追加事件)
    private func followed(_ script: Script) throws -> ChatFeed {
        let feed = ChatFeed()
        try feed.follow(script.session, chat: script.chatHandle, inbox: script.inboxHandle, registry: script.registry)
        return feed
    }

    /// 你来我往的一段对话。不放带动画的件(进行中、转圈的工具调用):出图要等画面停下来
    private func conversation(messageCount: Int) throws -> ChatFeed {
        let script = try Script()
        for index in 0..<messageCount {
            if index % 2 == 0 { try script.say("第 \(index) 句") } else { try script.reply("第 \(index) 句的回复。") }
        }
        return try followed(script)
    }

    // MARK: - 层叠:列表铺满,顶栏与输入卡片浮在上面

    @Test("消息列表铺到顶栏底下:长对话滚过之后,顶栏那一带有消息")
    func listRunsUnderHeader() async throws {
        let scrolled = try await render(feed: try conversation(messageCount: 30), size: short)
        let atTop = try await render(feed: try conversation(messageCount: 2), size: tall)
        // 顶栏高 48 点;比上面 42 点
        #expect(differingPixels(scrolled, atTop, rows: 0..<42) > 0)
    }

    @Test("内容不满一屏:第一条从顶栏底下的过渡以下开始,不被变淡、糊开;再往上是空的")
    func shortContentStartsBelowHeader() async throws {
        let brief = try await render(feed: conversation(messageCount: 2), size: tall)
        let empty = try await render(feed: ChatFeed(), size: tall)
        // 顶栏 48 点,过渡再往下伸 24;第一条的气泡从那儿开始
        #expect(differingPixels(brief, empty, rows: 0..<70) == 0)
        #expect(differingPixels(brief, empty, rows: 70..<102) > 0)
    }

    @Test("自动滚到底:最后一条停在输入卡片上方,卡片底下没有消息")
    func lastMessageClearsComposer() async throws {
        let scrolled = try await render(feed: try conversation(messageCount: 30), size: short)
        let empty = try await render(feed: ChatFeed(), size: short)
        // 窗高 580。输入卡片下留 12 点、卡片本身约 92 点,占 476–568:最下面 60 点(520–580)是卡片的下半截加底下的留白,
        // 这一带的列表只能与空列表时一模一样;400–460 在卡片上方,滚到底时最后几条消息就在这一带
        #expect(differingPixels(scrolled, empty, rows: 520..<580) == 0)
        #expect(differingPixels(scrolled, empty, rows: 400..<460) > 0)
    }

    // MARK: - 折叠:按轮排,过程收在组头下

    /// 两个一来一回的轮垫底,内容高过窗口的最小高度,理想高度才量得出后面那一轮的差别
    private func scriptWithPreamble() throws -> Script {
        let script = try Script()
        try script.say("第一句")
        try script.reply("回一。")
        try script.say("第二句")
        try script.reply("回二。")
        return script
    }

    /// 真 SwiftUI 布局一遍,返回理想高度(内容不满一屏时就是内容的高度)
    private func idealHeight(_ feed: ChatFeed) -> CGFloat {
        let suite = TestTempRoot.suiteName("chatLayout.height")
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let pin = ChatPinModel(defaults: UserDefaults(suiteName: suite)!)
        let host = NSHostingView(rootView: ChatView(feed: feed, input: ChatInputModel(), pin: pin, voice: makeVoice(),
                                                    onSend: { _, _, _ in }).environment(\.colorScheme, .dark))
        host.layoutSubtreeIfNeeded()
        return host.fittingSize.height
    }

    @Test("跑完的一轮:过程默认收起,只多出一条组头")
    func finishedTurnFoldsItsWork() throws {
        let plainScript = try scriptWithPreamble()
        try plainScript.say("第三句")
        try plainScript.reply("回三。")
        let foldedScript = try scriptWithPreamble()
        try foldedScript.say("第三句")
        try foldedScript.lookedUp("c6")
        try foldedScript.lookedUp("c7")
        try foldedScript.reply("回三。")
        let plain = idealHeight(try followed(plainScript))
        let folded = idealHeight(try followed(foldedScript))
        #expect(folded > plain)
        #expect(folded - plain < 50) // 组头加间距约 37 点;两条工具调用要是摊开,再加六十点以上
    }

    /// 最后一轮正在跑,后面跟着 `toolCount` 条连着的翻记录调用
    private func runningFeed(toolCount: Int) throws -> ChatFeed {
        let script = try scriptWithPreamble()
        try script.say("第三句")
        for index in 0..<toolCount { try script.lookedUp("c\(1006 + index)") }
        let feed = try followed(script)
        feed.turnBegan() // 「正在跑」是列表自己的界面态:投影不管开轮,由运行器报
        return feed
    }

    @Test("正在跑的一轮:不出组头,一条工具调用照常占着位置(连着的会合组,见下一条)")
    func runningTurnShowsItsWork() throws {
        // 一行工具调用加间距
        #expect(idealHeight(try runningFeed(toolCount: 1)) - idealHeight(try runningFeed(toolCount: 0)) > ActivityMetrics.minHitHeight)
    }

    /// 最后一轮正在跑:中间过程(一段说明加一条工具调用,`work` 为假时没有)、最后一句回复,再后面是插进来、还没轮到的一句(标「待处理」)
    private func runningFeedWithQueued(work: Bool) throws -> ChatFeed {
        let script = try scriptWithPreamble()
        try script.say("第三句")
        if work {
            try script.reply("我先翻一下这个月的记录,看看上次记在了哪一条笔记里;再对一下前几天的几条,确认是同一条;都对上了再说结果。")
            try script.lookedUp("c6")
        }
        try script.reply("找到了。")
        try script.queue("queued-1", "第四句")
        let feed = try followed(script)
        feed.turnBegan()
        return feed
    }

    @Test("运行中插进来的话一上屏,正在跑的那一轮不收起:中间过程还看得见")
    func pendingInputKeepsRunningTurnOpen() throws {
        // 这时若把前一轮当成跑完了,过程会收起、只多一条组头(约 37 点);摊开时多的是三行左右的说明加一条工具调用(一百点上下)
        #expect(idealHeight(try runningFeedWithQueued(work: true)) - idealHeight(try runningFeedWithQueued(work: false)) > 80)
    }

    @Test("连着的两条工具调用合成一组,默认收起:只占组头一行,与单独一条一样高")
    func consecutiveToolsCollapseIntoGroup() throws {
        let none = idealHeight(try runningFeed(toolCount: 0))
        let one = idealHeight(try runningFeed(toolCount: 1)) - none
        let two = idealHeight(try runningFeed(toolCount: 2)) - none
        #expect(two > 0)
        #expect(two == one)
    }

    @Test("没有最终回复的一轮(出错、被打断):过程默认摊开,看得到做了什么")
    func turnWithoutReplyStaysOpen() throws {
        let plainScript = try scriptWithPreamble()
        try plainScript.say("第三句")
        let plainFeed = try followed(plainScript)
        plainFeed.addNotice("出错:试了几次都不行")
        let openScript = try scriptWithPreamble()
        try openScript.say("第三句")
        try openScript.lookedUp("c6")
        let openFeed = try followed(openScript)
        openFeed.addNotice("出错:试了几次都不行")
        let plain = idealHeight(plainFeed)
        let open = idealHeight(openFeed)
        #expect(open - plain > 40) // 一行工具调用加间距
    }

    // MARK: - 出图与比对

    private struct NoImage: Error {}

    /// 一帧离屏渲染:图留给比对用,原始像素用来判断画面停没停
    @MainActor
    private final class Frame {
        let image: NSBitmapImageRep
        let bytes: Data

        init(_ host: NSView) throws {
            guard let image = host.bitmapImageRepForCachingDisplay(in: host.bounds), let data = image.bitmapData else {
                throw NoImage()
            }
            host.cacheDisplay(in: host.bounds, to: image)
            self.image = image
            bytes = Data(bytes: data, count: image.bytesPerRow * image.pixelsHigh)
        }

        func differs(from other: Frame, rows: Range<CGFloat>) -> Int {
            let scale = CGFloat(image.pixelsWide) / image.size.width
            let pixel = image.bitsPerPixel / 8
            let inset = Int(16 * scale) // 左右各去掉 16 点:避开滚动条
            var count = 0
            for y in Int(rows.lowerBound * scale)..<Int(rows.upperBound * scale) {
                for x in stride(from: inset, to: image.pixelsWide - inset, by: 2) {
                    let offset = y * image.bytesPerRow + x * pixel
                    if bytes[offset..<offset + pixel] != other.bytes[offset..<offset + pixel] { count += 1 }
                }
            }
            return count
        }
    }

    /// 按真实窗口的配置建窗(不上屏),等画面连着两帧一样再返回。窗口位置的自动保存名是写死的生产名,关窗后把测试进程里那条清掉
    private func render(feed: ChatFeed, size: NSSize) async throws -> Frame {
        let suite = TestTempRoot.suiteName("chatLayout")
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let controller = ChatWindowController(feed: feed, voice: makeVoice(),
                                              pinDefaults: UserDefaults(suiteName: suite)!) { _, _, _ in }
        let window = controller.makeWindow()
        defer {
            window.close()
            UserDefaults.standard.removeObject(forKey: "NSWindow Frame VelaChatWindow")
        }
        window.setContentSize(size)
        let host = try ChatWindowFixture.list(in: window)
        var frame = try Frame(host)
        for _ in 0..<20 { // 最多再等 6 秒
            try await Task.sleep(for: .seconds(0.3))
            let next = try Frame(host)
            if next.bytes == frame.bytes { return next }
            frame = next
        }
        Issue.record("画面 6 秒还没停下来,拿到的是中间一帧") // 没停下来就比,「一样」的断言会莫名其妙地失败,得让人看得出原因
        return frame
    }

    private func differingPixels(_ a: Frame, _ b: Frame, rows: Range<CGFloat>) -> Int {
        a.differs(from: b, rows: rows)
    }
}
