import AgentCore
import Foundation
import Testing
@testable import Session
@testable import Vela

/// 消息列表按轮排、过程收进折叠的拆法(ADR-0021 第 9 条,做法照 ZCode)。只测纯函数,不画界面
@MainActor
@Suite("对话窗口按轮折叠", .timeLimit(.minutes(5)))
struct ChatTurnsTests {
    private func message(_ id: Int, _ kind: ChatFeed.Kind, mark: ChatFeed.InputMark? = nil) -> ChatFeed.Message {
        .init(id: id, kind: kind, mark: mark)
    }

    private func tool(_ id: Int, _ name: String = MainAgentTools.searchToolName) -> ChatFeed.Message {
        message(id, .tool(callID: "c\(id)", name: name, summary: "查一查", status: .ok("")))
    }

    private func turn(_ firstID: Int, _ items: [ChatTurns.Turn.Item], running: Bool = false, finalReply: Bool = true,
                      openEnded: Bool = false) -> ChatTurns.Block {
        .turn(ChatTurns.Turn(firstID: firstID, items: items, isRunning: running, hasFinalReply: finalReply, isOpenEnded: openEnded))
    }

    private func shown(_ id: Int, _ kind: ChatFeed.Kind) -> ChatTurns.Turn.Item { .shown(message(id, kind)) }

    @Test("一句输入开一轮:打字的、语音的、事件来源标签都算;第一句输入之前的行是散行,照原样排")
    func inputStartsTurn() {
        let blocks = ChatTurns.blocks(messages: [
            message(1, .notice("已重新开始")),
            message(2, .user("第一句", .text)),
            message(3, .assistant("回一。")),
            message(4, .user("第二句", .voice)),
            message(5, .assistant("回二。")),
            message(6, .eventLabel("定时 · 喝水", .schedule)),
            message(7, .assistant("回三。")),
        ], isRunning: false)
        #expect(blocks == [
            .loose(messages: [message(1, .notice("已重新开始"))]),
            turn(2, [shown(2, .user("第一句", .text)), shown(3, .assistant("回一。"))]),
            turn(4, [shown(4, .user("第二句", .voice)), shown(5, .assistant("回二。"))]),
            turn(6, [shown(6, .eventLabel("定时 · 喝水", .schedule)), shown(7, .assistant("回三。"))]),
        ])
    }

    @Test("带卡的工具行跑完后不进折叠、留在原位;挨着的同标题合成一张,隔着别的就不合;从卡上点出来的那一轮不算「再聊」")
    func cardsStayOutside() {
        func carded(_ id: Int, _ title: String) -> ChatFeed.Message {
            .init(id: id, kind: tool(id).kind, mark: nil,
                  card: ToolCard(title: title, rows: [.init(text: "第 \(id) 条", button: .init(title: "勾掉", action: .say(text: "勾掉 \(id)")))]))
        }
        let messages = [
            message(1, .user("记三条", .text)),
            tool(2), carded(3, "已记下待办"), carded(4, "已记下待办"), carded(5, "待办 · 2 条"), tool(6), carded(7, "已记下待办"),
            message(8, .assistant("记好了。")),
        ]
        #expect(ChatTurns.blocks(messages: messages, isRunning: false) == [turn(1, [
            shown(1, .user("记三条", .text)),
            .history(messages: [tool(2)]),
            .card(messages: [carded(3, "已记下待办"), carded(4, "已记下待办")]),
            .card(messages: [carded(5, "待办 · 2 条")]),
            .history(messages: [tool(6)]),
            .card(messages: [carded(7, "已记下待办")]),
            shown(8, .assistant("记好了。")),
        ])])

        let clicked = messages + [message(9, .user("勾掉 3", .phone)), message(10, .assistant("勾了。"))]
        #expect(ChatTurns.liveCardTurns(in: ChatTurns.blocks(messages: clicked, isRunning: false)) == [1: ["勾掉 3"], 9: []])
        let moved = clicked + [message(11, .user("今天天气", .text))]
        #expect(ChatTurns.liveCardTurns(in: ChatTurns.blocks(messages: moved, isRunning: false)) == [11: []])
    }

    @Test("跑完的一轮:最后一段助手文字是最终回复,露在外面;它之前的工具调用与中间文字都收进过程;之后的提示行露在外面")
    func finishedTurnKeepsOnlyLastReply() {
        let blocks = ChatTurns.blocks(messages: [
            message(1, .user("问", .text)),
            tool(2), tool(3),
            message(4, .assistant("我先查查。")),
            tool(5),
            message(6, .assistant("查到了。")),
            message(7, .notice("已改写选中文字")),
        ], isRunning: false)
        #expect(blocks == [turn(1, [
            shown(1, .user("问", .text)),
            .history(messages: [tool(2), tool(3), message(4, .assistant("我先查查。")), tool(5)]),
            shown(6, .assistant("查到了。")),
            shown(7, .notice("已改写选中文字")),
        ])])
    }

    @Test("任务卡与提示行不进折叠,留在原来的位置;它们把过程隔成几段")
    func taskCardsAndNoticesStayVisible() {
        let blocks = ChatTurns.blocks(messages: [
            message(1, .user("问", .text)),
            tool(2),
            message(3, .task(taskID: "t-1")),
            message(4, .notice("没发出去")),
            tool(5),
            message(6, .assistant("好了。")),
        ], isRunning: false)
        #expect(blocks == [turn(1, [
            shown(1, .user("问", .text)),
            .history(messages: [tool(2)]),
            shown(3, .task(taskID: "t-1")),
            shown(4, .notice("没发出去")),
            .history(messages: [tool(5)]),
            shown(6, .assistant("好了。")),
        ])])
    }

    @Test("只有最后一轮跟着「正在跑」走:正在跑的轮没有最终回复,全是过程")
    func onlyLastTurnRuns() {
        let blocks = ChatTurns.blocks(messages: [
            message(1, .user("问", .text)),
            message(2, .assistant("回。")),
            message(3, .user("再问", .text)),
            tool(4),
            message(5, .assistant("先查查")),
        ], isRunning: true)
        #expect(blocks == [
            turn(1, [shown(1, .user("问", .text)), shown(2, .assistant("回。"))]),
            turn(3, [shown(3, .user("再问", .text)), .history(messages: [tool(4), message(5, .assistant("先查查"))])],
                 running: true, finalReply: false, openEnded: true),
        ])
    }

    @Test("没有最终回复的轮(出错、被打断、只派了活):过程后面没有回复可露,记下来")
    func turnWithoutReply() {
        let blocks = ChatTurns.blocks(messages: [message(1, .user("问", .text)), tool(2), message(3, .notice("出错:试了三次"))],
                                      isRunning: false)
        #expect(blocks == [turn(1, [shown(1, .user("问", .text)), .history(messages: [tool(2)]),
                                    shown(3, .notice("出错:试了三次"))], finalReply: false)])
    }

    @Test("每句输入各开一轮:连着的几句(运行中插进来的话、启动时攒下的几条)都露在外面,前一轮只有一句话、没有回复")
    func eachInputStartsItsOwnTurn() {
        let blocks = ChatTurns.blocks(messages: [
            message(1, .user("第一句", .text)), message(2, .user("第二句", .text)), message(3, .assistant("一起回。")),
        ], isRunning: false)
        #expect(blocks == [
            turn(1, [shown(1, .user("第一句", .text))], finalReply: false),
            turn(2, [shown(2, .user("第二句", .text)), shown(3, .assistant("一起回。"))]),
        ])
    }

    @Test("块与段的标识带种类,不与行的标识(消息号)撞")
    func identifiersDoNotCollide() {
        let blocks = ChatTurns.blocks(messages: [message(1, .user("问", .text)), tool(2), message(3, .assistant("回。"))],
                                      isRunning: false)
        #expect(blocks.map(\.id) == ["turn-1"])
        if case .turn(let turn) = blocks[0] {
            #expect(turn.items.map(\.id) == ["shown-1", "history-2", "shown-3"])
        }
    }

    @Test("运行中插进来的话一上屏(标「待处理」)还不算开过头:前一轮照旧在跑、不收起,它那一块跟着摊开;轮到它了前一轮才收起")
    func pendingInputDoesNotEndTheRunningTurn() {
        let opening = message(1, .user("问", .text)), lookUp = tool(2)
        let queued = message(3, .user("再问", .text), mark: .pending)
        #expect(ChatTurns.runningTurnID(messages: [opening, lookUp, queued], isRunning: true) == 1)
        #expect(ChatTurns.blocks(messages: [opening, lookUp, queued], isRunning: true) == [
            turn(1, [shown(1, .user("问", .text)), .history(messages: [lookUp])], running: true, finalReply: false),
            turn(3, [.shown(queued)], running: true, finalReply: false, openEnded: true),
        ])
        // 前一轮后面的活落到它名下(真实序列:只往后追加):两块都还在跑,照样摊开,不出组头
        let later = message(4, .assistant("找到了。"))
        #expect(ChatTurns.blocks(messages: [opening, lookUp, queued, later], isRunning: true) == [
            turn(1, [shown(1, .user("问", .text)), .history(messages: [lookUp])], running: true, finalReply: false),
            turn(3, [.shown(queued), .history(messages: [later])], running: true, finalReply: false, openEnded: true),
        ])
        // 轮到它了:标记去掉,它成了正在跑的那一轮,前一轮收起
        let started = message(3, .user("再问", .text))
        #expect(ChatTurns.blocks(messages: [opening, lookUp, started], isRunning: true) == [
            turn(1, [shown(1, .user("问", .text)), .history(messages: [lookUp])], finalReply: false),
            turn(3, [.shown(started)], running: true, finalReply: false, openEnded: true),
        ])
        #expect(ChatTurns.runningTurnID(messages: [opening, started], isRunning: false) == nil)
    }

    // MARK: - 计时

    private let t0 = Date(timeIntervalSince1970: 1_000)

    @Test("开跑起表,跑完结账;同一轮里消息再来不动表")
    func clocksStartAndSettle() {
        var clocks = TurnClocks()
        clocks.track(runningTurnID: 1, now: t0, allowStart: true)
        clocks.track(runningTurnID: 1, now: t0.addingTimeInterval(5), allowStart: false)
        #expect(clocks.workedFor.isEmpty)
        #expect(clocks.running?.startedAt == t0)
        clocks.track(runningTurnID: nil, now: t0.addingTimeInterval(32), allowStart: true)
        #expect(clocks.workedFor == [1: 32])
        #expect(clocks.running == nil)
        #expect(clocks.workedSeconds(of: 1, isLive: false, now: t0.addingTimeInterval(99)) == 32)
    }

    @Test("运行中轮到下一句(插话被读走):给前一轮结账,同时给新一轮起表,哪怕「正在跑」没有翻转过")
    func clocksSwitchTurnsMidRun() {
        var clocks = TurnClocks()
        clocks.track(runningTurnID: 1, now: t0, allowStart: true)
        clocks.track(runningTurnID: 3, now: t0.addingTimeInterval(10), allowStart: false)
        #expect(clocks.workedFor == [1: 10])
        clocks.track(runningTurnID: nil, now: t0.addingTimeInterval(25), allowStart: true)
        #expect(clocks.workedFor == [1: 10, 3: 15])
    }

    @Test("半路才打开窗口:原来没有表就不起,时长量不到")
    func clocksDoNotStartMidRun() {
        var clocks = TurnClocks()
        clocks.track(runningTurnID: 1, now: t0, allowStart: false)
        clocks.track(runningTurnID: 3, now: t0.addingTimeInterval(4), allowStart: false)
        clocks.track(runningTurnID: nil, now: t0.addingTimeInterval(8), allowStart: true)
        #expect(clocks.workedFor.isEmpty)
        #expect(clocks.workedSeconds(of: 1, isLive: false, now: t0.addingTimeInterval(9)) == nil)
    }

    @Test("刚跑完、账还没结的那一帧按此刻现算;还在跑的轮与没有表的轮不出秒数")
    func clocksShowElapsedBeforeSettling() {
        var clocks = TurnClocks()
        clocks.track(runningTurnID: 1, now: t0, allowStart: true)
        #expect(clocks.workedSeconds(of: 1, isLive: true, now: t0.addingTimeInterval(3)) == nil)
        #expect(clocks.workedSeconds(of: 1, isLive: false, now: t0.addingTimeInterval(12)) == 12)
        #expect(clocks.workedSeconds(of: 7, isLive: false, now: t0.addingTimeInterval(12)) == nil)
    }

    // MARK: - 组头文案

    @Test("组头:量到了时长写「已工作 N 秒」,量不到(回填的历史)写「已处理」")
    func historyLabel() {
        #expect(ChatTurns.historyLabel(workedSeconds: nil) == "已处理")
        #expect(ChatTurns.historyLabel(workedSeconds: 32) == "已工作 32 秒")
        #expect(ChatTurns.historyLabel(workedSeconds: 72) == "已工作 1 分 12 秒")
    }

    @Test("时长最多写两节,每节都不少一秒", arguments: [
        (seconds: 0.2, text: "1 秒"), (seconds: 12.4, text: "12 秒"), (seconds: 72, text: "1 分 12 秒"),
        (seconds: 3_661, text: "1 时 1 分"), (seconds: 90_000, text: "1 天 1 时"), (seconds: 172_800, text: "2 天"),
    ])
    func workedDuration(seconds: TimeInterval, text: String) {
        #expect(ChatTurns.worked(seconds) == text)
    }
}
