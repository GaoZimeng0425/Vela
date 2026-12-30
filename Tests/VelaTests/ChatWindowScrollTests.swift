import AppKit
import SessionCore
import SwiftUI
import Testing
import TestTempRoot
import TestWaits
@testable import Session
@testable import Vela

/// 对话窗口的消息列表往哪儿滚(判定的纯逻辑在 ChatScrollFollowTests):发出的话贴到可视范围顶部,该在的位置保持住。
/// 比的是消息列表那一块的画面(见 ChatWindowFixture.list)——同一台机器上离屏渲染是确定的,位置一样像素就一样。不断言具体颜色。
/// 消息列表跟会话投影走(同 ChatWindowLayoutTests 的做法):行从会话折出来。
/// 每条消息下面写着它的时刻:拿来比的两幅画面要出自同一场会话,或者同一刻记下的话,不然跨过整分就不一样
@MainActor
@Suite("对话窗口滚动位置", .windowTurn, .motionSwitch, .timeLimit(.minutes(5)))
struct ChatWindowScrollTests {
    private let size = NSSize(width: 440, height: 580)

    /// 比画面时跳过窗口顶上的这一截(顶栏)
    private let belowHeader: CGFloat = 72
    /// 窗高 580 时输入卡片占 476–568
    private let composerTop: CGFloat = 476

    /// 写得比一屏(412 点)还长的回复
    private static var fullReply: String { longReply + "\n\n" + longReply }

    private static let longReply = """
    我看了一下这个月的记录,情况是这样的:

    ## 结论

    - 周一到周三一共记了 12 条,其中 3 条是会议纪要
    - 周四之后没有新的记录
    - 上次提到的那本书的笔记在「待读」里

    最后一段是收尾:如果要我把这些整理成一篇周记,说一声就行。
    """

    private static func makeVoice() -> ChatVoiceInput {
        let coordinator = SessionCoordinator(dictation: AgentAssemblyTests.HoldingDictation(),
                                             agent: AgentAssemblyTests.HoldingDictation())
        return ChatVoiceInput(transcriber: AgentAssemblyTests.Transcriber(""), coordinator: coordinator,
                              onText: { _ in }, onError: { _ in })
    }

    /// 一场会话(照 ChatWindowLayoutTests 里的 Script)
    private final class Script {
        let store = SessionStore()
        let registry: SessionProjectionRegistry
        let inboxHandle: SessionProjectionHandle<InboxProjection>
        let chatHandle: SessionProjectionHandle<ChatProjection>
        let session: SessionLog
        let inbox: SessionCore.AgentInbox

        init() throws {
            registry = SessionProjectionRegistry(store: store)
            inboxHandle = try registry.register(InboxProjection())
            chatHandle = try registry.register(ChatProjection())
            session = try store.create("scroll-\(UUID().uuidString.prefix(8))")
            inbox = SessionCore.AgentInbox(session: session, handle: inboxHandle)
        }

        func say(_ text: String) throws {
            try session.append(.userMessage(user(id: "e\(session.seq.value)", text: text)), surfaceOp: .append)
        }

        func reply(_ text: String) throws {
            let message = SessionCore.AssistantMessage(id: "r\(session.seq.value)", content: [.text(TextBlock(text: text))],
                                                       source: ModelMessageSource(provider: "p", model: "m"))
            try session.append(.assistantMessage(AssistantMessageData(turn: 1, step: 1, message: message, stream: [])),
                               surfaceOp: .append)
        }

        /// 插进收件口、还没轮到的一句:一上屏标「待处理」
        func queue(_ id: String, _ text: String) throws {
            try inbox.append(.nextTurn, user(id: id, text: text))
        }

        private func user(id: String, text: String) -> UserMessage {
            let body = EventInputLabel.render(source: .text, title: id,
                                              body: PointingMessage.render(transcript: text, pointed: []))
            return UserMessage(id: id, content: [.text(TextBlock(text: body))], source: .user)
        }
    }

    private func followed(_ script: Script) throws -> ChatFeed {
        let feed = ChatFeed()
        try feed.follow(script.session, chat: script.chatHandle, inbox: script.inboxHandle, registry: script.registry)
        return feed
    }

    /// 一来一往、内容高过一屏的对话
    private func longConversation(turns: Int) throws -> Script {
        let script = try Script()
        for index in 0..<turns {
            try script.say("第 \(index) 句:帮我看一下这个月的记录")
            try script.reply(Self.longReply)
        }
        return script
    }

    // MARK: - 测试

    @Test("发出的话贴到可视范围顶部:长对话里发一句,它紧挨顶栏底下那段过渡,位置与对话的第一句一模一样;短回复来了也不动")
    func sentInputSitsBelowHeader() async throws {
        let script = try longConversation(turns: 6)
        let feed = try followed(script)
        let stage = try Stage(feed: feed)
        defer { stage.close() }
        let before = try await stage.shot()
        let count = feed.messages.count
        // 对照一:空对话里只有这一句——它就是对话的第一句。对照二:一打开就是「这一句加一段短回复」。对照三:一打开就是「这一句加两段回复」的对话。
        // 与正主同时记。对照二要有:最后一条写完的话常显复制按钮(ADR-0059),短回复来了按钮从这一句挪到回复上,
        // 跟只有这一句的对照一比,脚注那一行就不一样了
        let fresh = try Script(), answered = try Script(), filled = try Script()
        for each in [script, fresh, answered, filled] { try each.queue("sent-1", "新的一句") }
        #expect(await TestWaits.untilOnMain { feed.messages.count == count + 1 })
        let atTop = try await stage.shot()
        for each in [script, answered, filled] { try each.reply("好的。") }
        #expect(await TestWaits.untilOnMain { feed.messages.count == count + 2 })
        let afterShortReply = try await stage.shot()
        // 回复写满一屏:这一轮高出可视范围,列表跟着底走
        for each in [script, filled] { try each.reply(Self.fullReply) }
        #expect(await TestWaits.untilOnMain { feed.messages.count == count + 3 })
        let afterLongReply = try await stage.shot()

        let firstEver = try await withStage(feed: followed(fresh)) { try await $0.shot() }
        let afterShortReplyEver = try await withStage(feed: followed(answered)) { try await $0.shot() }
        let atEnd = try await withStage(feed: followed(filled)) { try await $0.shot() }

        // 发出的话(气泡加「待处理」)占可视范围顶上五十来点;短回复的气泡从 134 上下起,不进前一条比的那一带
        #expect(atTop.differs(from: firstEver, rows: belowHeader..<144) == 0)
        #expect(afterShortReply.differs(from: afterShortReplyEver, rows: belowHeader..<128) == 0)
        // 发出之前那里是更早的内容:证明上面两条不是空比空
        #expect(before.differs(from: firstEver, rows: belowHeader..<144) > 0)
        // 写满之后停在底,与一打开就这样长的对话一模一样;发出的话被顶出了可视范围(证明比的是变化过的画面)
        #expect(afterLongReply.differs(from: atEnd, rows: belowHeader..<(composerTop - 14)) == 0)
        #expect(afterLongReply.differs(from: afterShortReply, rows: belowHeader..<128) > 0)
    }

    @Test("跟到底:在输入框里打了多行字,输入卡片长高,列表内容的末尾还在卡片上方")
    func listStaysAtEndWhenComposerGrows() async throws {
        let script = try longConversation(turns: 4)
        let typed = try Stage(feed: followed(script))
        defer { typed.close() }
        let flat = try await typed.shot()
        typed.controller.input.draft = "第一行\n第二行\n第三行"
        let grown = try await typed.shot()

        // 对照:一打开输入框里就有这三行,列表停在底
        let reference = try await withStage(feed: followed(script), draft: "第一行\n第二行\n第三行") { try await $0.shot() }

        // 三行字把卡片顶边抬高三十多点;卡片上方留出十来点的余量,只比更上面的内容
        #expect(grown.differs(from: reference, rows: belowHeader..<(composerTop - 60)) == 0)
        // 卡片长高了,内容跟着往上挪:证明这条不是自己比自己
        #expect(grown.differs(from: flat, rows: belowHeader..<(composerTop - 60)) > 0)
    }

    @Test("跟到底:窗口拉高、再拉回,列表内容的末尾还在输入卡片上方(与没拉过、与一打开就这么高的一模一样)")
    func listStaysAtEndWhenWindowResizes() async throws {
        let script = try longConversation(turns: 4)
        let resized = try Stage(feed: followed(script))
        defer { resized.close() }
        let flat = try await resized.shot()
        resized.window.setContentSize(NSSize(width: 440, height: 700))
        let taller = try await resized.shot()
        resized.window.setContentSize(NSSize(width: 440, height: 580))
        let back = try await resized.shot()

        // 对照:一打开窗高就是 700 的对话窗口,列表停在底
        let reference = try await withStage(feed: followed(script), height: 700) { try await $0.shot() }

        // 窗高 700 时输入卡片占 596–688
        #expect(taller.differs(from: reference, rows: belowHeader..<(596 - 14)) == 0)
        // 拉回之后没跟上的话,内容的末尾会停在卡片上方一百来点处:这一带就与没拉过时不一样了
        #expect(back.differs(from: flat, rows: belowHeader..<(composerTop - 60)) == 0)
    }

    @Test("停在底时,最后一条消息与输入卡片之间留一道空,不贴着卡片")
    func lastMessageKeepsAGapAboveComposer() async throws {
        let atEnd = try await withStage(feed: followed(longConversation(turns: 3))) { try await $0.shot() }
        let empty = try await withStage(feed: ChatFeed()) { try await $0.shot() }
        // 那道空是 10 点(最后一条消息的底在 466 上下);不到 6 点就不算留了
        #expect((atEnd.lastRow(differingFrom: empty) ?? .infinity) <= composerTop - 6)
    }

    // MARK: - 窗口与出图

    /// 一扇不上屏的窗口,连着画面里的消息流。窗口位置的自动保存名是写死的生产名,关窗后把测试进程里那条清掉
    @MainActor
    private final class Stage {
        let controller: ChatWindowController
        let window: NSWindow
        private let suite: String
        private var previous: Shot?

        init(feed: ChatFeed, draft: String = "", height: CGFloat = 580) throws {
            suite = TestTempRoot.suiteName("chatScroll")
            controller = ChatWindowController(feed: feed, voice: ChatWindowScrollTests.makeVoice(),
                                              pinDefaults: UserDefaults(suiteName: suite)!) { _, _, _ in }
            controller.input.draft = draft
            window = controller.makeWindow()
            window.setContentSize(NSSize(width: 440, height: height))
        }

        /// 等画面连着两帧一样再出图(最多 6 秒;还没停下来就用手上这一帧,并记一条,免得「一样」的断言莫名其妙地失败)。
        /// 带动画的件(「进行中」那三个点、转圈的工具调用)在跑时画面永远停不下来:这类出图别开着运行态
        func shot() async throws -> Shot {
            var frame = try Shot(ChatWindowFixture.list(in: window))
            for _ in 0..<20 {
                try await Task.sleep(for: .seconds(0.3))
                let next = try Shot(ChatWindowFixture.list(in: window))
                if next.bytes == frame.bytes { return next }
                frame = next
            }
            Issue.record("画面 6 秒还没停下来,拿到的是中间一帧")
            return frame
        }

        func close() {
            window.close()
            UserDefaults().removePersistentDomain(forName: suite)
            UserDefaults.standard.removeObject(forKey: "NSWindow Frame VelaChatWindow")
        }
    }

    private func withStage<R>(feed: ChatFeed, draft: String = "", height: CGFloat = 580,
                              _ body: (Stage) async throws -> R) async throws -> R {
        let stage = try Stage(feed: feed, draft: draft, height: height)
        defer { stage.close() }
        return try await body(stage)
    }

    private struct NoImage: Error {}

    /// 一帧离屏渲染的原始像素
    @MainActor
    private struct Shot {
        let bytes: Data
        let pixelsWide: Int
        let bytesPerRow: Int
        let bitsPerPixel: Int
        let scale: CGFloat
        let pixelsHigh: Int

        init(_ host: NSView) throws {
            guard let image = host.bitmapImageRepForCachingDisplay(in: host.bounds), let data = image.bitmapData else {
                throw NoImage()
            }
            host.cacheDisplay(in: host.bounds, to: image)
            bytes = Data(bytes: data, count: image.bytesPerRow * image.pixelsHigh)
            pixelsWide = image.pixelsWide
            bytesPerRow = image.bytesPerRow
            bitsPerPixel = image.bitsPerPixel
            pixelsHigh = image.pixelsHigh
            scale = CGFloat(image.pixelsWide) / host.bounds.width
        }

        /// 这几行(单位是点)里,与另一帧不一样的像素数。左右各去掉 16 点,避开滚动条;横向隔一个像素取一个。
        /// 一个像素要有一路的值差过 `tolerance` 才算不一样:同一幅画在两个窗口里过的是不一样的合成路径,
        /// 抗锯齿的边缘会差几个色阶,按字节硬比会把这种看不出来的差别算成「挪了」
        /// (2026-12-30 在复制按钮的图标上量到:不透明度逐行一样,只差颜色通道)
        func differs(from other: Shot, rows: Range<CGFloat>) -> Int {
            var count = 0
            for pixelRow in pixelRows(rows) {
                for x in stride(from: inset, to: pixelsWide - inset, by: 2) where differs(from: other, pixelRow: pixelRow, x: x) {
                    count += 1
                }
            }
            return count
        }

        /// 色阶差不到这个数算一样:字挪了一个像素、多了一块少了一块,边缘的差都在一百阶上下,不会被它盖住
        private static let tolerance = 24

        private func differs(from other: Shot, pixelRow: Int, x: Int) -> Bool {
            let width = bitsPerPixel / 8
            let offset = pixelRow * bytesPerRow + x * width
            for i in 0..<width where abs(Int(bytes[offset + i]) - Int(other.bytes[offset + i])) > Self.tolerance { return true }
            return false
        }

        /// 与另一帧不一样的最下面一行像素的下沿(单位是点);整幅都一样返回 nil
        func lastRow(differingFrom other: Shot) -> CGFloat? {
            for pixelRow in (0..<pixelsHigh).reversed() where row(pixelRow, differsFrom: other) {
                return CGFloat(pixelRow + 1) / scale
            }
            return nil
        }

        private func row(_ pixelRow: Int, differsFrom other: Shot) -> Bool {
            stride(from: inset, to: pixelsWide - inset, by: 2).contains { differs(from: other, pixelRow: pixelRow, x: $0) }
        }

        private var inset: Int { Int(16 * scale) }

        private func pixelRows(_ rows: Range<CGFloat>) -> Range<Int> {
            Int(rows.lowerBound * scale)..<Int(rows.upperBound * scale)
        }
    }
}
