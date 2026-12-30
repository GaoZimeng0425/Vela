import AppKit
import StatusSurface
import SwiftUI
import Testing
@testable import Session
@testable import Vela

/// 复制消息的动作(ADR-0059 第一批):复制的内容对不对(纯文本与富文本)、什么时候出动作、「手机」标记、
/// 读屏里按钮单独一项。剪贴板写入换成记录用的,不碰用户真的剪贴板
@MainActor
@Suite("复制消息的动作", .serialized, .windowTurn, .motionSwitch, .timeLimit(.minutes(3)))
struct MessageCopyTests {
    private func height(_ view: some View, width: CGFloat = 400) -> CGFloat {
        _ = NSApplication.shared
        let host = NSHostingView(rootView: view.frame(width: width))
        host.layoutSubtreeIfNeeded()
        return host.fittingSize.height
    }

    /// 富文本里含 `needle` 的那一段开头处的属性
    private func attributes(_ rich: NSAttributedString, containing needle: String,
                            sourceLocation: SourceLocation = #_sourceLocation) throws -> [NSAttributedString.Key: Any] {
        let range = (rich.string as NSString).range(of: needle)
        #expect(range.location != NSNotFound, "「\(needle)」没在富文本里:\(rich.string)", sourceLocation: sourceLocation)
        return range.location == NSNotFound ? [:] : rich.attributes(at: range.location, effectiveRange: nil)
    }

    private func isBold(_ attributes: [NSAttributedString.Key: Any]) -> Bool {
        (attributes[.font] as? NSFont)?.fontDescriptor.symbolicTraits.contains(.bold) == true
    }

    private func isItalic(_ attributes: [NSAttributedString.Key: Any]) -> Bool {
        (attributes[.font] as? NSFont)?.fontDescriptor.symbolicTraits.contains(.italic) == true
    }

    /// 行内代码与代码块都应是同一枚基准等宽字(NSFont 的相等比较按描述符,字段一一对应)
    private func isMono(_ attributes: [NSAttributedString.Key: Any]) -> Bool {
        (attributes[.font] as? NSFont) == NSFont.monospacedSystemFont(ofSize: DesignTokens.Typography.monoSize, weight: .regular)
    }

    /// [策略:补测] 复制回复:纯文本口味是 Markdown 原文,富文本口味带标题、强调、行内代码、代码块、
    /// 列表、引用、链接;表格按制表符分列;代码块不带 ```
    @Test("[策略:补测] 复制回复:两种口味的内容与字形都对")
    func replyCarriesBothFlavors() throws {
        let markdown = """
        # 一级标题

        正文**加粗**、*斜体*、`行内代码`与[链接](https://example.com/vela)。

        ```swift
        let answer = 42
        ```

        - 第一项
        - 第二项

        > 引用一句话

        | 甲 | 乙 |
        | --- | --- |
        | 一 | 二 |
        """
        let payload = try #require(MessageCopy.payload(for: .assistant(markdown)))
        #expect(payload.plain == markdown, "纯文本口味是原文")
        let rich = try #require(payload.rich)
        #expect(!rich.string.contains("```"), "代码块不带标记:\(rich.string)")
        #expect(rich.string.contains("let answer = 42"))
        #expect(rich.string.contains("甲\t乙"), "表格按制表符分列:\(rich.string)")
        #expect(rich.string.contains("│ 引用一句话"))
        #expect(rich.string.contains("• 第一项"))
        let body = (try #require(attributes(rich, containing: "正文")[.font]) as? NSFont)?.pointSize ?? 0
        let heading = (try #require(attributes(rich, containing: "一级标题")[.font]) as? NSFont)?.pointSize ?? 0
        #expect(heading > body * 1.5, "标题比正文大:\(heading) 对 \(body)")
        #expect(isBold(try attributes(rich, containing: "加粗")))
        #expect(isItalic(try attributes(rich, containing: "斜体")))
        #expect(isMono(try attributes(rich, containing: "行内代码")))
        #expect(isMono(try attributes(rich, containing: "let answer = 42")))
        let link = try #require(try attributes(rich, containing: "链接")[.link] as? URL)
        #expect(link.absoluteString == "https://example.com/vela")
    }

    /// [策略:补测] 一项里有好几块的列表(两个段落、段落加代码块):符号只写在项的第一块上,后面的块不重复
    @Test("[策略:补测] 复制回复:多块的列表项只写一次符号")
    func listItemMarkOnce() throws {
        let rich = try #require(MessageCopy.attributed(from: "- 第一段\n\n  第二段\n\n  ```\n  代码\n  ```\n"))
        #expect(rich.string.contains("• 第一段"))
        #expect(!rich.string.contains("• 第二段"), "第二块不重复符号:\(rich.string)")
        #expect(!rich.string.contains("• 代码"), "代码块不重复符号:\(rich.string)")
    }

    /// [策略:补测] 复制用户的话:只有原话纯文本;别的行(工具行、提示行、来源标签)没有可复制的
    @Test("[策略:补测] 复制用户的话:只有原话纯文本,别的行不给")
    func userKeepsPlainSpeech() throws {
        let payload = try #require(MessageCopy.payload(for: .user("整理桌面", .voice)))
        #expect(payload.plain == "整理桌面")
        #expect(payload.rich == nil, "用户的话不带富文本口味")
        #expect(MessageCopy.payload(for: .tool(callID: "c1", name: "look", summary: "桌面", status: .ok(""))) == nil)
        #expect(MessageCopy.payload(for: .notice("已打断")) == nil)
        #expect(MessageCopy.payload(for: .eventLabel("每天 9 点", .schedule)) == nil)
    }

    /// [策略:补测] 写剪贴板的一步可换:换成年表记录,不碰真的剪贴板
    @Test("[策略:补测] 写剪贴板的一步可换")
    func writerIsSwappable() {
        var recorded: [(plain: String, rich: NSAttributedString?)] = []
        let original = MessageClipboard.write
        MessageClipboard.write = { plain, rich in recorded.append((plain, rich)) }
        defer { MessageClipboard.write = original }
        MessageClipboard.write("整理桌面", nil)
        MessageClipboard.write("回复原文", NSAttributedString(string: "回复"))
        #expect(recorded.map(\.plain) == ["整理桌面", "回复原文"])
        #expect(recorded.map { $0.rich == nil } == [true, false])
    }

    /// [策略:补测] 什么时候出动作:写完的回复与打了字的话给;正在写的回复、只带附件没打字的话、
    /// 工具行、提示行不给;常显只落在点名的这一条上
    @Test("[策略:补测] 什么时候出动作")
    func actionsOnlyWhereTheyBelong() throws {
        let time = Date()
        #expect(MessageActions.forRow(.init(id: 1, kind: .assistant("写完了"), mark: nil, time: time), isPinned: false) != nil)
        #expect(MessageActions.forRow(.init(id: 2, kind: .assistant("正在写"), mark: nil, time: nil), isPinned: false) == nil)
        #expect(MessageActions.forRow(.init(id: 3, kind: .user("整理桌面", .text), mark: nil, time: time), isPinned: false) != nil)
        #expect(MessageActions.forRow(.init(id: 4, kind: .user("", .text), mark: nil, time: time), isPinned: false) == nil)
        #expect(MessageActions.forRow(.init(id: 5, kind: .tool(callID: "c", name: "look", summary: "桌面", status: .ok("")),
                                            mark: nil, time: nil), isPinned: false) == nil)
        #expect(MessageActions.forRow(.init(id: 6, kind: .notice("已打断"), mark: nil, time: nil), isPinned: false) == nil)
        let pinned = try #require(MessageActions.forRow(.init(id: 7, kind: .assistant("写完了"), mark: nil, time: time), isPinned: true))
        #expect(pinned.pinned)
        let resting = try #require(MessageActions.forRow(.init(id: 8, kind: .assistant("写完了"), mark: nil, time: time), isPinned: false))
        #expect(!resting.pinned)
    }

    /// [策略:补测] 常显落在最后一条写完的话上:正在写的那条不算
    @Test("[策略:补测] 常显的是最后一条写完的话")
    func pinnedIsTheLatestWritten() {
        let time = Date()
        let messages = [
            ChatFeed.Message(id: 1, kind: .user("第一句", .text), mark: nil, time: time),
            ChatFeed.Message(id: 2, kind: .assistant("第一答"), mark: nil, time: time),
            ChatFeed.Message(id: 3, kind: .user("第二句", .text), mark: nil, time: time),
            ChatFeed.Message(id: 4, kind: .assistant("正在写"), mark: nil, time: nil),
        ]
        #expect(MessageActions.pinnedID(in: messages, draftID: 4) == 3)
        #expect(MessageActions.pinnedID(in: messages, draftID: nil) == 3) // 草稿没时刻,不靠 draftID 也对
        #expect(MessageActions.pinnedID(in: [], draftID: nil) == nil)
        // 最后一条是来源标签行(定时、Webhook 开的那一轮还没回):它没有动作,常显落在它前面最后一条写完的话上
        let withLabel = messages + [ChatFeed.Message(id: 5, kind: .eventLabel("每天 9 点", .schedule), mark: nil, time: time)]
        #expect(MessageActions.pinnedID(in: withLabel, draftID: nil) == 3)
    }

    /// [策略:补测] 手机发来的话标「手机」,语音标「语音」,打字不标;手机与语音的行一样高,
    /// 都比不标的(没有附注那一行)高——行画没画出来,靠比高判断
    @Test("[策略:补测] 「手机」标记与「语音」同款同行高")
    func phoneGetsItsTag() {
        let phone = MessageFootnote.tag(of: .phone)
        #expect(phone?.text == "手机" && phone?.symbol == "iphone")
        let voice = MessageFootnote.tag(of: .voice)
        #expect(voice?.text == "语音" && voice?.symbol == "mic.fill")
        #expect(MessageFootnote.tag(of: .text) == nil)
        let time = Date()
        func row(_ kind: ChatFeed.Kind, time: Date?) -> Vela.ChatRow { Vela.ChatRow(kind: kind, mark: nil, time: time, days: .shared) }
        let withPhoneMark = height(row(.user("整理桌面", .phone), time: time))
        #expect(withPhoneMark == height(row(.user("整理桌面", .voice), time: time)), "「手机」与「语音」的行一样高")
        // 打字的话不标来源:比时间: nil(整行附注都不画)拿来做「有附注那一行」的对照
        #expect(withPhoneMark > height(row(.user("整理桌面", .text), time: nil)) + 10, "手机的话带附注那一行,不比没有的矮")
    }

    /// 读屏:话与时间仍念成一项,复制按钮单独一项(不并进消息里)
    @Test("读屏:最后一条写完的回复带一枚单独的「复制」,话与时间仍念成一项")
    func copyIsASeparateAccessibilityItem() async throws {
        let feed = try ChatWindowFixture.conversation(rounds: 1)
        try await ChatWindowApprovalProbe.run(feed: feed) { probe in
            await probe.settles { probe.frame(containing: "第 0 句") != nil }
            let items = probe.items.map(\.text)
            #expect(items.contains { $0.contains("复制") }, "复制按钮不是单独的读屏项:\(items)")
            let time = DayClock.shared.label(try #require(feed.messages.last?.time))
            // 话与时间念成一项:那一项里同时有回复与它的时刻,时间没有单独成项
            #expect(items.contains { $0.contains("整理好了") && $0.contains(time) }, "话与时间仍念成一项:\(items)")
        }
    }
}
