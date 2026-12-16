import AppKit
import SwiftUI
import Testing
@testable import Session
@testable import Vela

/// 对话窗口的层叠与折叠(ADR-0021 第 8、9 条):消息列表铺满整张卡片,顶栏与输入卡片浮在它上面;消息按轮排,过程收在组头下。
/// 折叠量的是理想高度(内容不满一屏时就是内容的高度)。层叠看的是画面:SwiftUI 的滚动视图在宿主视图层级里找不到,
/// 滚动位置也没法从外面读,所以离屏渲染出图、同一次运行里两两对比——不比具体颜色(字体与系统版本会变),只比「这一带与空列表时一不一样」。
@MainActor
@Suite("对话窗口层叠与折叠", .timeLimit(.minutes(2)))
struct ChatWindowLayoutTests {
    private let short = NSSize(width: 440, height: 580)
    private let tall = NSSize(width: 440, height: 900)

    private func makeVoice() -> ChatVoiceInput {
        let coordinator = SessionCoordinator(dictation: AgentAssemblyTests.HoldingDictation(),
                                             agent: AgentAssemblyTests.HoldingDictation())
        return ChatVoiceInput(transcriber: AgentAssemblyTests.Transcriber(""), coordinator: coordinator,
                              onText: { _ in }, onError: { _ in })
    }

    private func message(_ id: Int, _ kind: ChatFeed.Kind) -> ChatFeed.Message {
        .init(id: id, kind: kind, mark: nil)  // id 从大数起,不与公开接口从 0 起的 id 撞号
    }

    private func tool(_ id: Int) -> ChatFeed.Message {
        message(id, .tool(callID: "c\(id)", name: "search_history", summary: "查一查", status: .ok("")))
    }

    /// 你来我往的一段对话。不放带动画的件(进行中、转圈的工具调用):出图要等画面停下来
    private func conversation(messageCount: Int) -> ChatFeed {
        let feed = ChatFeed()
        feed.messages = (0..<messageCount).map { index in
            let kind: ChatFeed.Kind = index % 2 == 0 ? .user("第 \(index) 句", .text) : .assistant("第 \(index) 句的回复。")
            return message(1000 + index, kind)
        }
        return feed
    }

    // MARK: - 层叠:列表铺满,顶栏与输入卡片浮在上面

    @Test("消息列表铺到顶栏底下:长对话滚过之后,顶栏那一带有消息")
    func listRunsUnderHeader() async throws {
        let scrolled = try await render(feed: conversation(messageCount: 30), size: short)
        let atTop = try await render(feed: conversation(messageCount: 2), size: tall)
        // 顶栏高 66 点;只比上面 60 点,避开顶栏下沿系统画的那条线
        #expect(differingPixels(scrolled, atTop, rows: 0..<60) > 0)
    }

    @Test("内容不满一屏:第一条从顶栏下面开始,顶栏底下是空的")
    func shortContentStartsBelowHeader() async throws {
        let brief = try await render(feed: conversation(messageCount: 2), size: tall)
        let empty = try await render(feed: ChatFeed(), size: tall)
        #expect(differingPixels(brief, empty, rows: 0..<60) == 0)
    }

    @Test("自动滚到底:最后一条停在输入卡片上方,卡片底下没有消息")
    func lastMessageClearsComposer() async throws {
        let scrolled = try await render(feed: conversation(messageCount: 30), size: short)
        let empty = try await render(feed: ChatFeed(), size: short)
        // 窗高 580。输入卡片下留 12 点、卡片本身约 92 点,占 476–568:最下面 60 点(520–580)是卡片的下半截加底下的留白,
        // 背后只能是与空列表时一模一样的卡片;400–460 在卡片上方,滚到底时最后几条消息就在这一带
        #expect(differingPixels(scrolled, empty, rows: 520..<580) == 0)
        #expect(differingPixels(scrolled, empty, rows: 400..<460) > 0)
    }

    // MARK: - 折叠:按轮排,过程收在组头下

    /// 两个一来一回的轮垫底,内容高过窗口的最小高度,理想高度才量得出后面那一轮的差别
    private func feedWithPreamble(_ tail: [ChatFeed.Message]) -> ChatFeed {
        let feed = ChatFeed()
        feed.messages = [message(1000, .user("第一句", .text)), message(1001, .assistant("回一。")),
                         message(1002, .user("第二句", .text)), message(1003, .assistant("回二。"))] + tail
        return feed
    }

    /// 真 SwiftUI 布局一遍,返回理想高度(内容不满一屏时就是内容的高度)
    private func idealHeight(_ feed: ChatFeed) -> CGFloat {
        let suite = "vela.tests.chatLayout.height.\(UUID().uuidString)"
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let pin = ChatPinModel(defaults: UserDefaults(suiteName: suite)!)
        let host = NSHostingView(rootView: ChatView(feed: feed, input: ChatInputModel(), pin: pin, voice: makeVoice(),
                                                    onSend: { _ in }, onClose: {}).environment(\.colorScheme, .dark))
        host.layoutSubtreeIfNeeded()
        return host.fittingSize.height
    }

    @Test("跑完的一轮:过程默认收起,只多出一条组头")
    func finishedTurnFoldsItsWork() {
        let input = message(1004, .user("第三句", .text)), reply = message(1005, .assistant("回三。"))
        let plain = idealHeight(feedWithPreamble([input, reply]))
        let folded = idealHeight(feedWithPreamble([input, tool(1006), tool(1007), reply]))
        #expect(folded > plain)
        #expect(folded - plain < 50)  // 组头加间距约 37 点;两条工具调用要是摊开,再加六十点以上
    }

    /// 最后一轮正在跑,后面跟着 `toolCount` 条连着的翻记录调用
    private func runningFeed(toolCount: Int) -> ChatFeed {
        let feed = feedWithPreamble([])
        feed.startTurn("第三句", source: .text)
        feed.messages += (0..<toolCount).map { tool(1006 + $0) }  // 「正在跑」是只读的:工具调用直接灌进去
        return feed
    }

    @Test("正在跑的一轮:不出组头,一条工具调用照常占着位置(连着的会合组,见下一条)")
    func runningTurnShowsItsWork() {
        #expect(idealHeight(runningFeed(toolCount: 1)) - idealHeight(runningFeed(toolCount: 0)) > 30)  // 一行工具调用加间距
    }

    /// 最后一轮正在跑:中间过程(一段说明加一条工具调用,`work` 为假时没有)、最后一句回复,再后面是插进来、还没轮到的一句(标「待处理」)
    private func runningFeedWithQueued(work: Bool) -> ChatFeed {
        let feed = feedWithPreamble([])
        feed.startTurn("第三句", source: .text)
        if work {
            feed.messages += [message(1005, .assistant("我先翻一下这个月的记录,看看上次记在了哪一条笔记里;再对一下前几天的几条,确认是同一条;都对上了再说结果。")), tool(1006)]
        }
        feed.messages += [message(1007, .assistant("找到了。"))]
        feed.addPendingInput(id: "queued-1", text: "第四句", source: .text)
        return feed
    }

    @Test("运行中插进来的话一上屏,正在跑的那一轮不收起:中间过程还看得见")
    func pendingInputKeepsRunningTurnOpen() {
        // 这时若把前一轮当成跑完了,过程会收起、只多一条组头(约 37 点);摊开时多的是三行左右的说明加一条工具调用(一百点上下)
        #expect(idealHeight(runningFeedWithQueued(work: true)) - idealHeight(runningFeedWithQueued(work: false)) > 80)
    }

    @Test("连着的两条工具调用合成一组,默认收起:只占组头一行,比单独一条还矮")
    func consecutiveToolsCollapseIntoGroup() {
        let none = idealHeight(runningFeed(toolCount: 0))
        let one = idealHeight(runningFeed(toolCount: 1)) - none
        let two = idealHeight(runningFeed(toolCount: 2)) - none
        #expect(two > 0)
        #expect(two < one)
    }

    @Test("没有最终回复的一轮(出错、被打断):过程默认摊开,看得到做了什么")
    func turnWithoutReplyStaysOpen() {
        let input = message(1004, .user("第三句", .text)), failure = message(1005, .notice("出错:试了几次都不行"))
        let plain = idealHeight(feedWithPreamble([input, failure]))
        let open = idealHeight(feedWithPreamble([input, tool(1006), failure]))
        #expect(open - plain > 40)  // 组头加一行工具调用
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
            let inset = Int(16 * scale)  // 左右各去掉 16 点:避开滚动条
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
        let suite = "vela.tests.chatLayout.\(UUID().uuidString)"
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let controller = ChatWindowController(feed: feed, voice: makeVoice(),
                                              pinDefaults: UserDefaults(suiteName: suite)!) { _ in }
        let window = controller.makeWindow()
        defer {
            window.close()
            UserDefaults.standard.removeObject(forKey: "NSWindow Frame VelaChatWindow")
        }
        window.setContentSize(size)
        let host = window.contentView!
        var frame = try Frame(host)
        for _ in 0..<20 {  // 最多再等 6 秒
            try await Task.sleep(for: .seconds(0.3))
            let next = try Frame(host)
            if next.bytes == frame.bytes { return next }
            frame = next
        }
        Issue.record("画面 6 秒还没停下来,拿到的是中间一帧")  // 没停下来就比,「一样」的断言会莫名其妙地失败,得让人看得出原因
        return frame
    }

    private func differingPixels(_ a: Frame, _ b: Frame, rows: Range<CGFloat>) -> Int {
        a.differs(from: b, rows: rows)
    }
}
