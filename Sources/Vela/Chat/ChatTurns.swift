import AgentCore
import Foundation
import Session

/// 消息列表按「轮」排,一轮里的过程收进折叠(ADR-0021 第 9 条;做法照 ZCode 的消息列表)。纯函数:只看消息与「正在跑」。
/// 一轮从一句输入开始(人或事件开的头),到下一句输入之前。轮里露在外面的只有输入、最终回复、任务卡、工具卡与提示行;
/// 最终回复之前的过程(工具调用、中间的文字)在这一轮结束后收进一个组头下;还在这次运行里的轮不出组头,过程直接排在下面。
enum ChatTurns {
    /// 列表里的一个块
    enum Block: Equatable {
        /// 还没有人说话时的散行(开头被截断的历史、「已重新开始」提示等):照原样排,不折叠
        case loose(messages: [ChatFeed.Message])
        /// 一轮
        case turn(Turn)

        /// 块的标识:按首条消息,带上种类——列表里的行按消息号标识,两边不能撞
        var id: String {
            switch self {
            case .loose(let messages): "loose-\(messages.first?.id ?? 0)"
            case .turn(let turn): "turn-\(turn.firstID)"
            }
        }

        /// 是一轮时它首条消息的号
        var firstID: Int? {
            if case .turn(let turn) = self { return turn.firstID }
            return nil
        }
    }

    struct Turn: Equatable {
        /// 一轮里的一段
        enum Item: Equatable {
            /// 过程:收进折叠组。相邻的过程行连成一段,中间被露在外面的行(任务卡、提示行)隔开就另起一段
            case history(messages: [ChatFeed.Message])
            /// 露在外面的一行:输入、来源标签、任务卡、最终回复、其后的提示行
            case shown(ChatFeed.Message)
            /// 带卡的工具调用(ADR-0069):留在原来的位置,不进折叠。挨着的、卡标题相同的几次合成一张
            case card(messages: [ChatFeed.Message])

            var id: String {
                switch self {
                case .history(let messages): "history-\(messages.first?.id ?? 0)"
                case .shown(let message): "shown-\(message.id)"
                case .card(let messages): "card-\(messages.first?.id ?? 0)"
                }
            }
        }

        /// 首条消息的号(折叠状态按它记)
        let firstID: Int
        let items: [Item]
        /// 还在这次运行里:正在跑的那一轮,或它后面还没轮到的轮(开着头的输入标着「待处理」)。
        /// 过程摊开、不出组头;里面的工具组照旧合组、默认收起
        let isRunning: Bool
        /// 有没有最终回复。没有的轮(出错、被打断、只派了活)过程默认摊开,不然这一轮看着像什么都没发生
        let hasFinalReply: Bool
        /// 这一轮从开到关用了几秒(账上记的,ADR-0059 第二批);还在跑的、旧账没记的为 nil——组头退回去看计时器
        var duration: TimeInterval?
        /// 在跑、又是列表的最后一块:末尾那一段过程还会接着长,那一段末尾的工具组还没闭合
        var isOpenEnded = false

        /// 第 `index` 段末尾的工具组是不是还没闭合:还会接着长,或组里有一步还在跑
        /// (在跑时用户又插进一句,后面多了一块,可手上这一步没完,组头不能写成「已…」)
        func isOpenEnd(at index: Int) -> Bool {
            if isOpenEnded, index == items.count - 1 { return true }
            guard isRunning, case .history(let messages) = items[index] else { return false }
            for message in messages.reversed() {
                guard case .tool(_, _, _, let status) = message.kind else { return false }
                if case .running = status { return true }
            }
            return false
        }
    }

    static func blocks(messages: [ChatFeed.Message], isRunning: Bool) -> [Block] {
        // 正在跑的那一轮与它后面的轮都在这次运行里:后面的还没轮到(插队的话一上屏就占了一块),
        // 前一轮后面的活还会陆续落到它们名下,所以跟着摊开,不出组头
        let running = runningTurnID(messages: messages, isRunning: isRunning)
        var blocks: [Block] = []
        var loose: [ChatFeed.Message] = []
        var turn: [ChatFeed.Message] = []
        var live = false // 走到正在跑的那一轮起为真
        for message in messages {
            if startsTurn(message) {
                if !turn.isEmpty { blocks.append(.turn(make(turn, running: live))) }
                if message.id == running { live = true }
                if !loose.isEmpty { blocks.append(.loose(messages: loose)); loose = [] }
                turn = [message]
            } else if turn.isEmpty {
                loose.append(message)
            } else {
                turn.append(message)
            }
        }
        if !turn.isEmpty { blocks.append(.turn(make(turn, running: live, openEnded: live))) }
        if !loose.isEmpty { blocks.append(.loose(messages: loose)) }
        return blocks
    }

    /// 正在跑的那一轮(首条消息的号):最后一句已经开了头的输入所在的轮。标着「待处理」的输入还没轮到,不算开过头;
    /// 没有正在跑的运行时为 nil
    static func runningTurnID(messages: [ChatFeed.Message], isRunning: Bool) -> Int? {
        guard isRunning else { return nil }
        for message in messages.reversed() where startsTurn(message) && message.mark != .pending { return message.id }
        return messages.last(where: startsTurn)?.id // 一句开了头的都没有(不该出现):照旧算最后一轮
    }

    /// 哪几轮的工具卡上还有「替你说一句」的按钮:轮首条消息的号 → 那之后从卡上说过的话(对应的按钮变灰)。
    /// 只有最近一轮有:卡是当时的样子,再聊别的之后就不给改的按钮了。从卡上点出来的那几轮不算「再聊」——
    /// 一张清单上要能接着点第二条、第三条。是不是点出来的看那句话与哪张卡上的一样:在手机上点的、重启之前点的都认得
    static func liveCardTurns(in blocks: [Block]) -> [Int: Set<String>] {
        lazy var offered = Set(blocks.flatMap(sayings))
        var live: [Int: Set<String>] = [:]
        var spoken: Set<String> = []
        for case .turn(let turn) in blocks.reversed() {
            live[turn.firstID] = spoken
            guard case .shown(let opener)? = turn.items.first, case .user(let text, _) = opener.kind, offered.contains(text) else { break }
            spoken.insert(text)
        }
        return live
    }

    /// 一块里的卡上「替你说一句」的那些话
    private static func sayings(in block: Block) -> [String] {
        guard case .turn(let turn) = block else { return [] }
        return turn.items.flatMap { item -> [String] in
            guard case .card(let messages) = item else { return [] }
            return messages.flatMap { $0.card?.rows ?? [] }.compactMap { row in
                if case .say(let text)? = row.button?.action { text } else { nil }
            }
        }
    }

    /// 组头的文案:量到了时长写「已工作 N 秒」,量不到(回填的历史)写「已处理」
    static func historyLabel(workedSeconds: TimeInterval?) -> String {
        guard let workedSeconds else { return "已处理" }
        return "已工作 " + worked(workedSeconds)
    }

    /// 时长写成「12 秒」「1 分 12 秒」「2 时 3 分」:最多两节,每节都不少一秒
    static func worked(_ seconds: TimeInterval) -> String {
        let total = max(1, Int(seconds.rounded()))
        let (days, hours, minutes, rest) = (total / 86_400, total % 86_400 / 3_600, total % 3_600 / 60, total % 60)
        let parts: [(Int, String)] = [(days, "天"), (hours, "时"), (minutes, "分"), (rest, "秒")]
        return parts.filter { $0.0 > 0 }.prefix(2).map { "\($0.0) \($0.1)" }.joined(separator: " ")
    }

    private static func make(_ messages: [ChatFeed.Message], running: Bool, openEnded: Bool = false) -> Turn {
        // 跑完的轮:最后一段助手文字是最终回复;还在跑时哪段是最终的没定,一律当过程
        let finalReply = running ? nil : messages.last { if case .assistant = $0.kind { true } else { false } }
        var items: [Turn.Item] = []
        var pending: [ChatFeed.Message] = []
        func flush() {
            if !pending.isEmpty { items.append(.history(messages: pending)); pending = [] }
        }
        for message in messages {
            // 任务卡与提示行不进折叠:卡上有放行与停止按钮,提示行(已取消、出错)得看得见
            if message.id == finalReply?.id || isShownAsIs(message) {
                flush()
                items.append(.shown(message))
            } else if let card = message.card {
                flush()
                if case .card(let before)? = items.last, before[0].card?.title == card.title {
                    items[items.count - 1] = .card(messages: before + [message])
                } else {
                    items.append(.card(messages: [message]))
                }
            } else {
                pending.append(message)
            }
        }
        flush()
        let summary = finalReply?.turn
        return Turn(firstID: messages[0].id, items: items, isRunning: running, hasFinalReply: finalReply != nil,
                    duration: summary?.durationMs.map { TimeInterval($0) / 1000 }, isOpenEnded: openEnded)
    }

    private static func startsTurn(_ message: ChatFeed.Message) -> Bool {
        switch message.kind {
        case .user, .eventLabel: true
        case .assistant, .tool, .notice, .task: false
        }
    }

    private static func isShownAsIs(_ message: ChatFeed.Message) -> Bool {
        switch message.kind {
        case .user, .eventLabel, .notice, .task: true
        case .assistant, .tool: false
        }
    }
}

/// 看着跑的计时:只算从开跑起看着的那些轮(回填的历史没有时刻,半路才开始看的没看到开头,都量不到)。
/// 记着正在跑的那一轮的起跑时刻;正在跑的轮换了就给前一轮结账、给新一轮起表,跑完结账。
/// 纯状态,放在 ``TurnClockMonitor`` 这个共享对象里:对话窗口与远程适配器读同一份(ADR-0036 留给第 4 步的注意 ③)
struct TurnClocks: Equatable {
    /// 正在跑的那一轮的表:轮首条消息的号、起跑时刻
    struct RunningTurn: Equatable {
        let firstID: Int
        let startedAt: Date
    }

    /// 各轮用了几秒,按轮首条消息的号
    private(set) var workedFor: [Int: TimeInterval] = [:]
    /// 正在跑的那一轮的表
    private(set) var running: RunningTurn?

    /// 跟着正在跑的那一轮走(`runningTurnID` 为 nil 是没在跑)。`allowStart`:这次是因为开跑才来的,允许从没表起一张;
    /// 运行中来的调用只换表——原来有表的换到新一轮上接着计,原来没表的(半路打开窗口)照旧不起
    mutating func track(runningTurnID: Int?, now: Date, allowStart: Bool) {
        let hadClock = running != nil
        if let clock = running, clock.firstID != runningTurnID {
            workedFor[clock.firstID] = now.timeIntervalSince(clock.startedAt)
            running = nil
        }
        if running == nil, let runningTurnID, allowStart || hadClock { running = RunningTurn(firstID: runningTurnID, startedAt: now) }
    }

    /// 这一轮用了几秒。落了账的用账上的;刚跑完、账还没结的那一帧按此刻现算,组头不至于先闪一下「已处理」
    func workedSeconds(of turnID: Int, isLive: Bool, now: Date) -> TimeInterval? {
        if let stored = workedFor[turnID] { return stored }
        if let clock = running, clock.firstID == turnID, !isLive { return now.timeIntervalSince(clock.startedAt) }
        return nil
    }
}
