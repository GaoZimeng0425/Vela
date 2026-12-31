import AgentCore
import AppKit
import SessionCore
import StatusSurface
import SwiftUI
import Testing
import TestWaits
@testable import Session
@testable import Vela

/// 消息下面那一行:时间、语音、标记写在同一行;读屏与消息念成一项;写完、摘掉标记、过零点时别的东西不动
@MainActor
@Suite("消息下面的时间", .serialized, .windowTurn, .motionSwitch, .timeLimit(.minutes(5)))
struct MessageFootnoteTests {
    typealias Row = Vela.ChatRow
    typealias Mark = ChatFeed.InputMark

    private static let zone = TimeZone(secondsFromGMT: 8 * 3600)!
    /// 当地 2026-12-24 20:00
    private static let evening = Date(timeIntervalSince1970: 1_798_113_600)
    /// 当地 2026-12-24 14:32
    private static let afternoon = evening.addingTimeInterval(-(5 * 3600 + 28 * 60))

    private let days = DayClock(timeZone: zone) { evening }

    private func height(_ view: some View, width: CGFloat = 400) -> CGFloat {
        _ = NSApplication.shared
        let host = NSHostingView(rootView: view.frame(width: width))
        host.layoutSubtreeIfNeeded()
        return host.fittingSize.height
    }

    private func width(_ view: some View) -> CGFloat {
        _ = NSApplication.shared
        return NSHostingView(rootView: view).fittingSize.width
    }

    private func row(_ kind: ChatFeed.Kind, mark: Mark? = nil, time: Date? = afternoon, isDraft: Bool = false) -> Row {
        Row(kind: kind, mark: mark, time: time, isDraft: isDraft, days: days)
    }

    @Test("读屏把消息与它的时间念成一项:用户的话、回复、来源标签都有,提示行没有")
    func readAsOneItem() async throws {
        let rows = VStack {
            row(.user("整理桌面", .voice), mark: .pending)
            row(.assistant("**整理**好了"))
            row(.eventLabel("每天 9 点", .schedule))
            row(.notice("已打断"), time: nil)
        }
        try await TaskCardAccessibilityTests.withWindow(rows, width: 400) { window in
            _ = try await TaskCardAccessibilityTests.item(window) { $0.contains("14:32") }
            let texts = ChatWindowApprovalProbe.items(in: window).map(\.text)
            #expect(texts.count == 4, "\(texts)")
            for (text, words) in zip(texts, [["整理桌面", "待处理", "语音", "14:32"], ["整理", "好了", "14:32"], ["定时", "每天 9 点", "14:32"], ["已打断"]]) {
                #expect(words.allSatisfy(text.contains), "\(text)")
            }
        }
    }

    @Test("对话窗口里:每条消息下面有它自己的时间,工具行没有")
    func shownInTheChatWindow() async throws {
        let feed = ChatFeed()
        let kinds: [ChatFeed.Kind] = [.user("整理桌面", .text), .tool(callID: "c1", name: "look", summary: "桌面", status: .ok("")), .assistant("整理好了")]
        let time = Date()
        feed.turnBegan() // 过程摊开着
        feed.messages = kinds.enumerated().map { .init(id: $0.offset + 1, kind: $0.element, mark: nil, time: time) }
        let written = MessageTime.label(time, now: time)
        try await ChatWindowApprovalProbe.run(feed: feed) { probe in
            await probe.settles { probe.frame(containing: "整理好了") != nil }
            let texts = probe.items.map(\.text)
            #expect(!written.isEmpty && texts.filter { $0.contains(written) }.count == 2, "\(texts)")
            #expect(texts.contains { $0.contains("看屏幕") && !$0.contains(written) })
        }
    }

    @Test("「语音」、标记与时间在同一行:多一样、少一样、写法长短,整行高度都一样")
    func oneLine() {
        let plain = height(row(.user("整理桌面", .text)))
        #expect(plain > height(row(.user("整理桌面", .text), time: nil)) + 10)
        for mark in [Mark.pending, .unprocessed, .unsent, nil] {
            for source in [ChatFeed.Source.voice, .phone, .text] {
                for daysAgo in [0.0, 1, 2, 400] {
                    #expect(height(row(.user("整理桌面", source), mark: mark, time: Self.afternoon.addingTimeInterval(-daysAgo * 86_400))) == plain,
                            "\(String(describing: mark)) \(source) \(daysAgo) 天前")
                }
            }
        }
        #expect(height(row(.eventLabel("每天 9 点", .schedule))) == height(row(.eventLabel("每天 9 点", .schedule), time: nil)))
    }

    @Test("用户的话:时间贴着气泡的右边,前面有没有「语音」、标记都一样,字不截断")
    func timeSitsAtTheEdge() throws {
        let size = CGSize(width: 300, height: 60)
        let top = height(row(.user("整理桌面", .text), time: nil)) + 4
        for (source, mark) in [(ChatFeed.Source.text, nil), (.voice, nil), (.text, Mark.pending), (.voice, .unprocessed)] {
            let shown = row(.user("整理桌面", source), mark: mark).frame(maxHeight: .infinity, alignment: .top).modifier(GlassCard(castsShadow: false))
            let edge = try OffscreenInk.of(shown, size: size, dark: true, in: CGRect(x: size.width - 7, y: top, width: 7, height: 16))
            #expect(edge.contrast >= 4.5, "\(source) \(String(describing: mark)):右边 7 点里没有字,\(edge.contrast)")
        }
        // 两个字的宽加上图标,不会比这还窄
        let extra = width(MessageFootnote(source: .voice, time: Self.afternoon, days: days)) - width(MessageFootnote(time: Self.afternoon, days: days))
        let word = width(Text("语音").font(DesignTokens.Typography.caption))
        let icon = width(Text(Image(systemName: "mic.fill")).font(DesignTokens.Typography.caption))
        #expect(extra > word + icon)
    }

    @Test("读不到时刻就不写,也不留空行")
    func nothingWithoutTime() {
        let bubble = Text("好了").font(DesignTokens.Typography.body).padding(.vertical, ChatStyle.bubbleVerticalInset)
        #expect(height(row(.assistant("好了"), time: nil)) == height(bubble))
    }

    /// 只量一行放得下的:折行、分段的回复,纯文本换成 markdown 时气泡自己会变高变矮,不归时间这一行管
    @Test("回复正在写时先占好时间那一行的 18 点:写完只是字出现,整行高度不变")
    func draftReservesTheLine() {
        let bubble = height(row(.assistant("整理好了。"), time: nil))
        #expect(height(row(.assistant("整理好了。"), time: nil, isDraft: true)) == bubble + 18)
        #expect(height(row(.assistant("整理好了。"))) == bubble + 18)
    }

    @Test("在对话窗口里写完一条:上面的话、回复自己、下面的「进行中」一点不挪,列表也不滚")
    func landingMovesNothing() async throws {
        let script = try MessageScript()
        let feed = ChatFeed()
        try script.say("整理桌面")
        try feed.follow(script.session, chat: script.chat, inbox: script.inbox, registry: script.registry)
        feed.turnBegan()
        feed.handle(TextDelta("整理好了,放在桌面上。")) // 一行放得下,理由同上一条
        try await ChatWindowApprovalProbe.run(feed: feed) { probe in
            /// 「进行中」紧跟在回复下面:它没挪,回复那一行就没变高
            @MainActor func frames() -> [CGRect?] {
                ["整理桌面", "进行中"].map { probe.frame(containing: $0) } + [probe.list?.documentView?.frame, probe.list?.documentVisibleRect]
            }
            var seen: [[CGRect?]] = []
            await probe.settles {
                seen.append(frames())
                return seen.count > 6 && Set(seen.suffix(6).map { "\($0)" }).count == 1
            }
            let writing = frames()
            let bubble = try #require(probe.frame(containing: "整理好了"))
            #expect(!writing.contains(nil), "\(writing)")
            // 要找的字拿消息自己的时刻算,不拿此刻:跑着跑着跨过整分,两个就不一样了
            let asked = try #require(feed.messages.first?.time)
            #expect(probe.frame(containing: DayClock.shared.label(asked)) != nil) // 用户那句有时间
            try script.reply("整理好了,放在桌面上。")
            await probe.settles { feed.draftID == nil && feed.messages.last?.time != nil }
            probe.refresh()
            #expect(frames() == writing)
            let landed = try #require(probe.frame(containing: "整理好了"))
            #expect(landed.origin == bubble.origin && landed.width == bubble.width)
            let replied = try #require(feed.messages.last?.time)
            #expect(probe.items.contains { $0.text.contains("整理好了") && $0.text.contains(DayClock.shared.label(replied)) }) // 念成一项
            #expect(probe.item(DayClock.shared.label(replied)) == nil) // 时间不是单独的一项
        }
    }

    @Test("带时间的长对话:从最顶上一步跳到底,当场就正好到底;列表的高不多算也不少算", arguments: [3, 16, 30], [false, true])
    func jumpToTheEndLandsAtTheEnd(rounds: Int, covered: Bool) async throws {
        try await ChatWindowApprovalProbe.run(feed: ChatWindowFixture.conversation(rounds: rounds)) { probe in
            let last = "第 \(rounds - 1) 版"
            await probe.settles { probe.frame(containing: last) != nil }
            let list = try #require(probe.list), page = try #require(list.documentView)
            if covered {
                await probe.ask("t1", "执行命令?\necho 1\necho 2\necho 3")
                await probe.settles { probe.cover != nil }
            }
            probe.scroll(list, to: .minY)
            await probe.settles { probe.frame(containing: "第 0 句") != nil }
            let said = try #require(probe.frame(containing: "第 0 句")), next = try #require(probe.frame(containing: "第 1 句"))
            probe.scroll(list, to: .maxY)
            @MainActor func gap() -> CGFloat { page.frame.height + list.contentInsets.bottom - list.contentView.bounds.maxY }
            #expect(abs(gap()) <= 0.5, "跳完离底 \(gap())")
            await probe.settles { probe.frame(containing: last) != nil }
            #expect(abs(gap()) <= 0.5, "停稳离底 \(gap())")
            // 每轮一样高:最后一条的底 = 第一句的顶 + 轮数 × 一轮 - 轮与轮之间那一档
            let bottom = try #require(probe.frame(containing: last)).maxY + list.contentView.bounds.minY
            let top = said.minY - list.contentInsets.top
            #expect(abs(bottom - top - (CGFloat(rounds) * (next.minY - said.minY) - 12)) <= 0.5, "最后一条的底在 \(bottom)")
        }
    }

    @Test("开着窗口跨过零点:不用重开,「14:32」自己变成「昨天 14:32」")
    func midnightPasses() async throws {
        var now = Self.evening
        let center = NotificationCenter()
        let clock = DayClock(timeZone: Self.zone, center: center) { now }
        try await TaskCardAccessibilityTests.withWindow(Row(kind: .assistant("好了"), time: Self.afternoon, days: clock), width: 400) { window in
            let before = try await TaskCardAccessibilityTests.item(window) { $0.contains("14:32") }
            #expect(!before.text.contains("昨天"))
            now = Self.evening.addingTimeInterval(4 * 3600)
            center.post(name: .NSCalendarDayChanged, object: nil)
            _ = try await TaskCardAccessibilityTests.item(window) { $0.contains("昨天 14:32") }
        }
    }

    @Test("时间的字压在窗口的玻璃底上,深浅两套都读得清", arguments: [false, true])
    func isReadable(dark: Bool) throws {
        let size = CGSize(width: 200, height: 80)
        let shown = row(.assistant("好")).frame(maxHeight: .infinity, alignment: .top)
        let line = height(row(.assistant("好"), time: nil))
        let ink = try OffscreenInk.of(shown.modifier(GlassCard(castsShadow: false)), size: size, dark: dark,
                                      in: CGRect(x: 2, y: line + 2, width: 40, height: 18))
        #expect(ink.contrast >= 4.5, "\(ink.contrast)")
    }
}

/// 一场会话与往里追加的话
@MainActor
private struct MessageScript {
    let store = SessionStore()
    let registry: SessionProjectionRegistry
    let chat: SessionProjectionHandle<ChatProjection>
    let inbox: SessionProjectionHandle<InboxProjection>
    let session: SessionLog

    init() throws {
        registry = SessionProjectionRegistry(store: store)
        inbox = try registry.register(InboxProjection())
        chat = try registry.register(ChatProjection())
        session = try store.create("time-\(UUID().uuidString.prefix(8))")
    }

    func say(_ text: String) throws {
        let body = EventInputLabel.render(source: .text, title: "u1", body: PointingMessage.render(transcript: text, pointed: []))
        try session.append(.userMessage(UserMessage(id: "u1", content: [.text(TextBlock(text: body))], source: .user)), surfaceOp: .append)
    }

    func reply(_ text: String) throws {
        let message = SessionCore.AssistantMessage(id: "r1", content: [.text(TextBlock(text: text))],
                                                   source: ModelMessageSource(provider: "p", model: "m"))
        try session.append(.assistantMessage(AssistantMessageData(turn: 1, step: 1, message: message, stream: [])), surfaceOp: .append)
    }
}
