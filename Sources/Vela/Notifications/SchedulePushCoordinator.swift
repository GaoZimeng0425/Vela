import EventCore
import Foundation
import RemoteBridgeProto
import Session
import TaskBoard

/// 「定时开的那一串事情做完了」→ 推给手机(ADR-0061)。听主 Agent 每一轮收尾,三条都成立才推一条:
/// 这一轮有输入的根是定时事件;这一轮里没人插话;这条链上没有还在跑的任务
/// (只派了活的那一轮不推,结果回来、活都结束了的那一轮才推)。被用户停掉的不推。
/// 活在进程全程(组装根持有),订阅不用手摘:回调只 weak 住自己
@MainActor
final class SchedulePushCoordinator {
    /// 正文最多留多少字(全文在对话里)
    static let bodyLimit = 300
    /// 读不出定时项的标题时的称呼
    static let fallbackTitle = "定时的事"

    private let eventsUnderRoot: @Sendable (Int) async -> [SubscriberEvent]
    private let unfinished: @MainActor (String) -> Bool
    private let push: @MainActor (Vela_Remote_V1_Push) -> Void
    private let now: @MainActor () -> Date
    private let newID: @MainActor () -> String

    /// `eventsUnderRoot`:按根序号查这条链上的全部事件(组装根传事件库);`unfinished`:一件任务还在不在跑(问任务看板)
    init(eventsUnderRoot: @escaping @Sendable (Int) async -> [SubscriberEvent],
         unfinished: @escaping @MainActor (String) -> Bool,
         push: @escaping @MainActor (Vela_Remote_V1_Push) -> Void,
         now: @escaping @MainActor () -> Date = Date.init,
         newID: @escaping @MainActor () -> String = { UUID().uuidString }) {
        self.eventsUnderRoot = eventsUnderRoot
        self.unfinished = unfinished
        self.push = push
        self.now = now
        self.newID = newID
    }

    /// 接到主 Agent 的运行器上:每一轮收尾报一份
    convenience init(main: MainAgentRunner, feed: ChatFeed?,
                     eventsUnderRoot: @escaping @Sendable (Int) async -> [SubscriberEvent],
                     unfinished: @escaping @MainActor (String) -> Bool,
                     push: @escaping @MainActor (Vela_Remote_V1_Push) -> Void,
                     now: @escaping @MainActor () -> Date = Date.init,
                     newID: @escaping @MainActor () -> String = { UUID().uuidString }) {
        self.init(eventsUnderRoot: eventsUnderRoot, unfinished: unfinished, push: push, now: now, newID: newID)
        main.onTurnEnded { [weak self, feed] end in
            // 这一轮首行的行号要在下一轮开始前读:列表里最后一条读了的事件标签就是它
            self?.handle(end, turnRowID: Self.turnRowID(in: feed?.messages ?? []))
        }
    }

    /// 一轮收尾了(测试也可以直接调)
    func handle(_ end: MainTurnEnd, turnRowID: Int) {
        let roots = end.roots.filter { $0.type.hasPrefix("schedule.") }
        // 人插了话的回复是回给人的;人停掉的不算做完
        guard !roots.isEmpty, !end.answeredPerson, end.ending != .interrupted else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            var title = Self.fallbackTitle
            for root in roots {
                let chain = await self.eventsUnderRoot(root.seq)
                // 这条链上还有在跑的任务:这一轮只是派了活,结果回来那一轮再推
                if Self.hasRunningTask(in: chain, unfinished: self.unfinished) { return }
                if let rootEvent = chain.first(where: { $0.seq == root.seq }), !rootEvent.summary.isEmpty {
                    title = rootEvent.summary
                }
            }
            self.push(Self.push(end, title: title, turnRowID: turnRowID, at: self.now(), id: self.newID()))
        }
    }

    // MARK: - 判定(纯函数)

    /// 这条链上派出去的任务里还有在跑的:认派活那条事件(`task.<类型>`,主体是任务号)。
    /// 主 Agent 派的与直通套出来的编号写法不同,按事件类型认
    static func hasRunningTask(in chain: [SubscriberEvent], unfinished: (String) -> Bool) -> Bool {
        chain.contains { event in
            guard case .dispatch? = TaskEventType(event.type) else { return false }
            return event.subject.map(unfinished) == true
        }
    }

    /// 这一轮首行的行号:列表里最后一条读了的事件标签(没读走的标着「未处理」,不算);读不出是 0
    static func turnRowID(in messages: [ChatFeed.Message]) -> Int {
        for message in messages.reversed() {
            guard case .eventLabel = message.kind else { continue }
            return message.mark == nil ? message.id : 0
        }
        return 0
    }

    /// 一轮收尾 → 一条推送:正常收尾写「做完了」与回复的开头,其余写「没做成」与原因
    static func push(_ end: MainTurnEnd, title: String, turnRowID: Int, at date: Date, id: String) -> Vela_Remote_V1_Push {
        let done = end.ending == .done
        return .with {
            $0.pushID = id
            $0.kind = done ? .scheduleDone : .scheduleFailed
            $0.title = "定时「\(title)」\(done ? "做完了" : "没做成")"
            $0.body = Self.excerpt(done ? end.reply : end.reason ?? end.reply)
            $0.finishedAtMs = Int64((date.timeIntervalSince1970 * 1_000).rounded())
            $0.turnRowID = Int64(turnRowID)
        }
    }

    /// 回复的开头:去掉排版记号、空白并成一处,截到 [bodyLimit] 字
    static func excerpt(_ text: String) -> String {
        var plain = text
        for pattern in ["```[a-zA-Z]*", "`", "!\\[([^\\]]*)\\]\\([^)]*\\)", "\\[([^\\]]*)\\]\\([^)]*\\)",
                        "(?m)^#{1,6} ", "(?m)^\\s*[-*+] ", "(?m)^\\s*\\d+\\. ", "(?m)^> ?", "\\*\\*|__"] {
            // 链接只留文字:方括号里的那一组。单星的斜体记号不去:去掉会把 `file_name` 这种词改坏
            plain = plain.replacingOccurrences(of: pattern, with: pattern.hasPrefix("!\\[") || pattern.hasPrefix("\\[") ? "$1" : "",
                                               options: .regularExpression)
        }
        let folded = plain.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard folded.count > bodyLimit else { return folded }
        return String(folded.prefix(bodyLimit)) + "…"
    }
}
