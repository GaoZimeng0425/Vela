import CoreGraphics
import Testing
@testable import Session
@testable import Vela

/// 用户消息指示条的纯逻辑:哪些算一条、这一轮归谁、太多时怎么摆
@MainActor
@Suite("消息指示条")
struct MessageRailTests {
    private func message(_ id: Int, _ kind: ChatFeed.Kind) -> ChatFeed.Message {
        ChatFeed.Message(id: id, kind: kind, mark: nil)
    }

    @Test("只有人说的话算:打字、语音算;定时、Webhook、任务结果、系统提示、任务卡不算")
    func onlyPeople() {
        let marks = MessageRail.Marks([
            message(1, .user("打字的", .text)),
            message(2, .assistant("回复")),
            message(3, .eventLabel("晨报", .schedule)),
            message(4, .eventLabel("构建", .webhook)),
            message(5, .eventLabel("结果", .task)),
            message(6, .notice("已重新开始")),
            message(7, .task(taskID: "t1")),
            message(8, .user("语音的", .voice)),
            message(9, .user("不是人打的", .task)), // 来源不是人的,就算长成用户行也不算
        ])
        #expect(marks.items.map(\.id) == [1, 8])
    }

    @Test("事件开的那一轮归到它前面那句人话;第一句人话之前的归第一句")
    func owners() {
        let marks = MessageRail.Marks([
            message(9, .eventLabel("晨报", .schedule)),
            message(1, .user("甲", .text)),
            message(-2, .eventLabel("构建", .webhook)),
            message(3, .user("乙", .text)),
        ])
        #expect(marks.owner(of: 9) == 1)
        #expect(marks.owner(of: 1) == 1)
        #expect(marks.owner(of: -2) == 1)
        #expect(marks.owner(of: 3) == 3)
        #expect(marks.owner(of: nil) == 1)
    }

    @Test("开头那句话:换行收成空格、太长截掉;只带附件的报附件名")
    func summaries() {
        #expect(MessageRail.summary(text: "  第一行\n\n第二行 ", attachmentNames: []) == "第一行 第二行")
        #expect(MessageRail.summary(text: String(repeating: "长", count: 300), attachmentNames: []).count == MessageRail.summaryLength)
        #expect(MessageRail.summary(text: "", attachmentNames: ["周报.pdf", "图.png"]) == "附件:周报.pdf、图.png")
    }

    @Test("放得下:间距用常规的,全部都出,不渐隐")
    func roomy() {
        let layout = MessageRail.Layout(count: 5, current: 2, maxHeight: 300)
        #expect(layout.pitch == MessageRail.pitch && layout.range == 0..<5)
        #expect(!layout.fadesTop && !layout.fadesBottom)
    }

    @Test("多一些:间距压缩,整列不超过限高,仍然全部都出")
    func compressed() {
        let layout = MessageRail.Layout(count: 30, current: 0, maxHeight: 300)
        #expect(layout.pitch < MessageRail.pitch && layout.pitch >= MessageRail.minPitch)
        #expect(layout.range == 0..<30 && layout.height <= 300)
    }

    @Test("再多:只出当前那条附近的一段,随当前移动,没露全的那头渐隐", arguments: [0, 100, 199])
    func windowed(current: Int) {
        let layout = MessageRail.Layout(count: 200, current: current, maxHeight: 300)
        #expect(layout.pitch < MessageRail.minPitch + 1 && layout.pitch >= MessageRail.minPitch && layout.height <= 300)
        #expect(layout.range.contains(current) && layout.range.count == Int(300 / MessageRail.minPitch))
        #expect(layout.fadesTop == (layout.range.lowerBound > 0))
        #expect(layout.fadesBottom == (layout.range.upperBound < 200))
    }

    @Test("渐隐:没露全的那一头,靠边 4 条越往外越淡;露全的那头不淡")
    func fading() {
        let middle = MessageRail.Layout(count: 200, current: 100, maxHeight: 300)
        let ends = [0, 1, 2, 3, 4].map { middle.opacity(at: middle.range.lowerBound + $0) }
        #expect(ends == [0.25, 0.5, 0.75, 1, 1])
        #expect(middle.opacity(at: middle.range.upperBound - 1) == 0.25)
        let first = MessageRail.Layout(count: 200, current: 0, maxHeight: 300)
        #expect(first.opacity(at: 0) == 1 && first.opacity(at: first.range.upperBound - 1) == 0.25)
    }

    @Test("间距的两档:常规 12、下限 6,同手机")
    func pitches() {
        #expect(MessageRail.pitch == 12 && MessageRail.minPitch == 6)
    }

    @Test("不到两条、或地方连两格都放不下:不出")
    func hidden() {
        #expect(MessageRail.Layout(count: 1, current: 0, maxHeight: 300).range.isEmpty)
        #expect(MessageRail.Layout(count: 9, current: 0, maxHeight: 10).range.isEmpty)
    }
}
