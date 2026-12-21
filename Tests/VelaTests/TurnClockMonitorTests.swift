import Foundation
import SessionCore
import TestWaits
import Testing
@testable import Session
@testable import Vela

/// 各轮计时的共享对象(ADR-0036 留给第 4 步的注意 ③):订阅消息列表、合并到下一拍再 track,
/// 窗口与远程适配器读同一份。计时账的规矩在 ChatTurnsTests(TurnClocks 纯状态),这里测共享对象的接线。
/// 摆行的输入是列表自己的行(负数行号):开头的输入是 -1,第二句是 -2。feed 跟着一场真会话(endTurn 的
/// 「正在跑」翻转要经 refresh 的 render 才发布,没跟会话的列表收不了尾)
@MainActor
@Suite("TurnClockMonitor", .timeLimit(.minutes(1)))
struct TurnClockMonitorTests {
    private let t0 = Date(timeIntervalSince1970: 1_000)
    /// 测试里摆的输入落的行号(addUnsentInput 依次 -1、-2)
    private let firstRow = -1
    private let secondRow = -2

    /// 入账的一句用户话(不带来源标签):投影里折成用户行,开一轮
    private static func said(_ text: String) -> String { "用户说:「\(text)」" }

    /// 跟着一场真会话的列表,先摆一句开着头的输入(轮首行),这样「正在跑的那一轮」有名字
    private func feedWithOpeningInput() throws -> ChatFeed {
        let store = SessionStore()
        let registry = SessionProjectionRegistry(store: store)
        let chat = try registry.register(ChatProjection())
        let inbox = try registry.register(InboxProjection())
        let session = try store.create("clock-\(UUID().uuidString.prefix(8))")
        let feed = ChatFeed()
        try feed.follow(session, chat: chat, inbox: inbox, registry: registry)
        feed.addUnsentInput(id: "e1", text: "问", source: .text)
        return feed
    }

    @Test("开跑起表:下一拍才有值(合并到下一拍再 track),起跑时刻交得出")
    func startsOnTheBeatAfterRunBegins() async throws {
        let feed = try feedWithOpeningInput()
        let clock = TestClock(t0)
        let monitor = TurnClockMonitor(now: { clock.read })
        monitor.observe(feed)
        feed.turnBegan()
        #expect(monitor.startedAtMs(of: firstRow) == 0)  // 还没到下一拍:量不到
        #expect(await TestWaits.untilOnMain { monitor.startedAtMs(of: self.firstRow) != 0 })
        #expect(monitor.startedAtMs(of: firstRow) == Int64(t0.timeIntervalSince1970 * 1000))
    }

    @Test("跑完结账:时长留账上,起跑时刻不再有;量到的秒数给组头")
    func settlesWhenRunEnds() async throws {
        let feed = try feedWithOpeningInput()
        let clock = TestClock(t0)
        let monitor = TurnClockMonitor(now: { clock.read })
        monitor.observe(feed)
        feed.turnBegan()
        #expect(await TestWaits.untilOnMain { monitor.startedAtMs(of: self.firstRow) != 0 })
        clock.advance(by: 32)
        feed.endTurn(.done, reason: nil)
        #expect(await TestWaits.untilOnMain { monitor.startedAtMs(of: self.firstRow) == 0 })
        #expect(monitor.workedSeconds(of: firstRow, isLive: false, now: clock.read) == 32)
    }

    @Test("换了一场对话:行号从头排,上一场的账清掉,同号的轮不冒用上一场的时长")
    func clearsTheLedgerWhenTheConversationChanges() async throws {
        let store = SessionStore()
        let registry = SessionProjectionRegistry(store: store)
        let chat = try registry.register(ChatProjection())
        let inbox = try registry.register(InboxProjection())
        // 往会话里写一句用户话:投影行,两场会话都从行号 0 起
        func say(_ session: SessionLog, _ text: String) throws {
            try session.append(
                .userMessage(UserMessage(id: UUID().uuidString,
                                         content: [.text(TextBlock(text: Self.said(text)))], source: .user)),
                surfaceOp: .append)
        }
        let clock = TestClock(t0)
        let monitor = TurnClockMonitor(now: { clock.read })
        let feed = ChatFeed()
        let openingRow = 0

        let first = try store.create("clock-first-\(UUID().uuidString.prefix(8))")
        try feed.follow(first, chat: chat, inbox: inbox, registry: registry)
        try say(first, "第一场的第一句")
        monitor.observe(feed)
        feed.turnBegan()
        #expect(await TestWaits.untilOnMain { monitor.startedAtMs(of: openingRow) != 0 })
        clock.advance(by: 32)
        feed.endTurn(.done, reason: nil)
        #expect(await TestWaits.untilOnMain { monitor.workedSeconds(of: openingRow, isLive: false, now: clock.read) == 32 })

        // 换一场对话:跟上一场新会话,第一句输入落在同一个行号上
        let second = try store.create("clock-second-\(UUID().uuidString.prefix(8))")
        try feed.follow(second, chat: chat, inbox: inbox, registry: registry)
        try say(second, "第二场的第一句")
        monitor.trackWithFeed()
        #expect(monitor.workedSeconds(of: openingRow, isLive: false, now: clock.read) == nil)
    }

    @Test("运行中轮到下一句(同一拍里只有列表变了):给前一轮结账,同时给新一轮起表")
    func switchesClocksMidRun() async throws {
        let feed = try feedWithOpeningInput()
        let clock = TestClock(t0)
        let monitor = TurnClockMonitor(now: { clock.read })
        monitor.observe(feed)
        feed.turnBegan()
        #expect(await TestWaits.untilOnMain { monitor.startedAtMs(of: self.firstRow) != 0 })
        feed.addUnsentInput(id: "e2", text: "再问", source: .text)  // 行到达,「正在跑」没翻转
        clock.advance(by: 10)
        #expect(await TestWaits.untilOnMain { monitor.startedAtMs(of: self.secondRow) != 0 })
        #expect(monitor.workedSeconds(of: firstRow, isLive: false, now: clock.read) == 10)
        #expect(monitor.startedAtMs(of: secondRow) == Int64(t0.addingTimeInterval(10).timeIntervalSince1970 * 1000))
    }

    @Test("适配器读行之前同步 track:没到下一拍也拿得到刚起好的表(trackWithFeed 先于读行)")
    func synchronousTrackBeforeReading() throws {
        let feed = try feedWithOpeningInput()
        let clock = TestClock(t0)
        let monitor = TurnClockMonitor(now: { clock.read })
        monitor.observe(feed)
        feed.turnBegan()
        monitor.trackWithFeed()  // 适配器的读行路径先调它
        #expect(monitor.startedAtMs(of: firstRow) == Int64(t0.timeIntervalSince1970 * 1000))
    }

    @Test("半路才开始看(没看到开跑):不起表,量不到")
    func doesNotStartMidRun() async throws {
        let feed = try feedWithOpeningInput()
        feed.turnBegan()  // 没人看着
        let monitor = TurnClockMonitor(now: { t0 })
        monitor.observe(feed)  // 接手时已在跑:上一拍 isRunning = true,与这一拍相同,不起表
        feed.addUnsentInput(id: "e3", text: "第三句", source: .text)
        try await Task.sleep(for: .milliseconds(30))  // 让那一拍跑完
        #expect(monitor.startedAtMs(of: secondRow) == 0)
        #expect(monitor.workedSeconds(of: secondRow, isLive: true, now: t0) == nil)
    }

    @Test("同一份对象:窗口与适配器读到的秒数一致")
    func sharedByWindowAndAdapter() async throws {
        let feed = try feedWithOpeningInput()
        let clock = TestClock(t0)
        let monitor = TurnClockMonitor(now: { clock.read })
        monitor.observe(feed)
        feed.turnBegan()
        #expect(await TestWaits.untilOnMain { monitor.startedAtMs(of: self.firstRow) != 0 })
        clock.advance(by: 15)
        feed.endTurn(.done, reason: nil)
        #expect(await TestWaits.untilOnMain { monitor.startedAtMs(of: self.firstRow) == 0 })
        // 组头(ChatView)与远程适配器都经这一个对象读:拿到的秒数一样
        let fromView = monitor.workedSeconds(of: firstRow, isLive: false, now: clock.read)
        let fromAdapter = monitor.workedSeconds(of: firstRow, isLive: false, now: clock.read)
        #expect(fromView == 15 && fromAdapter == 15)
    }
}

/// 可拨的「现在」(与 RemoteBridgeTests 的 TestClock 同形,那里的是测试目标私有的)
final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(_ start: Date) {
        current = start
    }

    func advance(by interval: TimeInterval) {
        lock.lock()
        current = current.addingTimeInterval(interval)
        lock.unlock()
    }

    var read: Date {
        lock.lock()
        defer { lock.unlock() }
        return current
    }
}
