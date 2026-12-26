import SwiftUI
import Testing
@testable import Session
@testable import Vela

/// 对话窗口的消息列表往哪儿滚(docs/design/chat-window.md「消息列表」「动效」):发出的话贴到可视范围顶部,该在的位置保持住。
/// 滚动位置从外面读不到、滚动的手势在测试进程里驱动不了,这里把列表几何的一拍拍变化喂给判定,交回「这一拍该做什么」;
/// 序列取自探针在真实窗口里量到的(回复在写、窗口拉高拉回、越过底被拉回、回弹)。位置本身靠离屏出图(ChatWindowScrollTests)
@MainActor
@Suite("对话窗口往哪儿滚", .timeLimit(.minutes(1)))
struct ChatScrollFollowTests {
    private func message(_ id: Int, _ kind: ChatFeed.Kind, mark: ChatFeed.InputMark? = nil) -> ChatFeed.Message {
        .init(id: id, kind: kind, mark: mark)
    }

    /// 一句人说的(上屏标「待处理」)
    private func said(_ id: Int, _ source: ChatFeed.Source = .text) -> ChatFeed.Message {
        message(id, .user("第 \(id) 句", source), mark: .pending)
    }

    private func replied(_ id: Int) -> ChatFeed.Message { message(id, .assistant("回。")) }

    /// 列表的一拍几何:窗高 580 的对话窗口,顶栏 64、输入卡片 104、可视范围 412 高。
    /// `offset` 是列表的偏移,`content` 是内容的高;停在底时偏移 = 内容的高 − 476
    private func list(_ offset: CGFloat, content: CGFloat, container: CGFloat = 412) -> ScrollGeometry {
        ScrollGeometry(contentOffset: CGPoint(x: 0, y: offset), contentSize: CGSize(width: 440, height: content),
                       contentInsets: EdgeInsets(top: 64, leading: 0, bottom: 104, trailing: 0),
                       containerSize: CGSize(width: 440, height: container))
    }

    /// 一份往上翻着、没在追的状态
    private func scrolledAway() -> ChatScrollFollow {
        var scroll = ChatScrollFollow()
        #expect(scroll.geometryChanged(from: list(524, content: 1000), to: list(200, content: 1000), now: .now) == .userMoved)
        #expect(!scroll.follows)
        return scroll
    }

    // MARK: - 「回到最新」出不出

    @Test("离底超过那道门槛才出:刚到门槛不出,多一点就出;跟着底时内容一下长高很多也不出")
    func latestShowsPastTheGap() {
        let gap = ChatScrollFollow.latestGap
        #expect(gap == 56) // 手机端同一个数
        var near = ChatScrollFollow()
        let now = ContinuousClock.now
        #expect(near.geometryChanged(from: list(524, content: 1000), to: list(524 - gap, content: 1000), now: now) == .userMoved)
        #expect(!near.follows && !near.offersLatest)
        _ = near.geometryChanged(from: list(524 - gap, content: 1000), to: list(523 - gap, content: 1000), now: now)
        #expect(near.offersLatest)

        var following = ChatScrollFollow()
        #expect(following.geometryChanged(from: list(524, content: 1000), to: list(524, content: 1400), now: now) == .realign(againLater: false))
        #expect(!following.offersLatest)
    }

    @Test("翻上去出,翻回底收")
    func latestFollowsTheUsersHand() {
        var scroll = scrolledAway()
        #expect(scroll.offersLatest)
        _ = scroll.geometryChanged(from: list(200, content: 1000), to: list(524, content: 1000), now: .now)
        #expect(!scroll.offersLatest)
    }

    @Test("点开一段过程把列表撑长、停在上面:出;换了一场对话、重新打开窗口就收")
    func latestAfterOpeningHistory() {
        var scroll = ChatScrollFollow()
        scroll.historyOpened("turn-1")
        #expect(!scroll.offersLatest) // 还没长出来
        _ = scroll.geometryChanged(from: list(524, content: 1000), to: list(524, content: 1200), now: .now)
        #expect(scroll.offersLatest)

        var switched = scroll
        switched.messagesChanged(from: [said(1), replied(2)], to: [])
        #expect(!switched.offersLatest)
        scroll.reappeared()
        #expect(!scroll.offersLatest)
    }

    @Test("点了「回到最新」:收走、重新跟着走;点开着的过程不动,全收起来照旧跟")
    func latestRequestedFollowsAgain() {
        var scroll = scrolledAway()
        let now = ContinuousClock.now
        scroll.latestRequested()
        #expect(scroll.follows && !scroll.offersLatest && !scroll.isScrolling)
        scroll.noteScrollRequested()
        #expect(scroll.geometryChanged(from: list(200, content: 1000), to: list(524, content: 1000), now: now) == .none)
        let later = now + .seconds(2)
        #expect(scroll.geometryChanged(from: list(524, content: 1000), to: list(524, content: 1040), now: later) == .realign(againLater: false))
    }

    @Test("点了之后马上往上翻:立刻算他的,不拽回去")
    func scrollingUpRightAfterLatestTakesOver() {
        var scroll = scrolledAway()
        let now = ContinuousClock.now
        scroll.latestRequested()
        scroll.noteScrollRequested()
        _ = scroll.geometryChanged(from: list(200, content: 1000), to: list(524, content: 1000), now: now)
        #expect(scroll.geometryChanged(from: list(524, content: 1000), to: list(300, content: 1000), now: now + .milliseconds(50)) == .userMoved)
        #expect(!scroll.follows && scroll.offersLatest)
    }

    // MARK: - 临时行换成真的那一行

    private func words(_ id: Int, _ text: String = "带图的一句") -> ChatFeed.Message {
        message(id, .user(text, .text), mark: .pending)
    }

    @Test("同一拍换行号:不是新发的,贴顶的号跟过去;整张列表只有这一行时也不当成换了对话", arguments: [[], [1, 2]])
    func swappingTheTemporaryRow(history: [Int]) {
        var scroll = ChatScrollFollow()
        let before = history.map { replied($0) }
        let first = scroll.messagesChanged(from: before, to: before + [words(-1)])
        #expect(!first)
        #expect(scroll.sentChange == .sent(-1))
        let swapped = scroll.messagesChanged(from: before + [words(-1)], to: before + [words(9)])
        #expect(!swapped)
        #expect(scroll.sentChange == .renamed(-1, 9))
        #expect(scroll.sentID == 9)
    }

    @Test("撤下之后过一拍真的那一行才到(启动期「待发送」):不再走一次,照样贴顶", arguments: [[], [1, 2]])
    func temporaryRowReturningLater(history: [Int]) {
        var scroll = ChatScrollFollow()
        let before = history.map { replied($0) }
        _ = scroll.messagesChanged(from: before, to: before + [words(-1)])
        _ = scroll.messagesChanged(from: before + [words(-1)], to: before)
        _ = scroll.messagesChanged(from: before, to: before + [words(9)])
        #expect(scroll.sentChange == .none)
        #expect(scroll.sentID == 9)
        // 之后再发一句一样的,照常是新发的
        _ = scroll.messagesChanged(from: before + [words(9)], to: before + [words(9), words(10)])
        #expect(scroll.sentChange == .sent(10))
    }

    // MARK: - 动画走着

    @Test("动画走着:那几拍不算用户,内容长高也不补,「回到最新」不闪出来")
    func glidingBeatsAreNotTheUser() {
        var scroll = scrolledAway()
        let now = ContinuousClock.now
        scroll.latestRequested()
        scroll.glideBegan()
        #expect(scroll.geometryChanged(from: list(200, content: 1000), to: list(300, content: 1000), now: now) == .none)
        #expect(scroll.geometryChanged(from: list(300, content: 1000), to: list(280, content: 1200), now: now) == .none)
        #expect(scroll.isGliding && scroll.follows && !scroll.offersLatest && !scroll.isScrolling)
    }

    @Test("走完交回瞬时跟底:迟到的往下那几拍不算用户,回复再长照旧补")
    func glideEndReturnsToInstantFollowing() {
        var scroll = ChatScrollFollow()
        let now = ContinuousClock.now
        scroll.glideBegan()
        scroll.glideEnded(now: now)
        #expect(!scroll.isGliding)
        #expect(scroll.geometryChanged(from: list(400, content: 1000), to: list(524, content: 1000), now: now) == .none)
        #expect(!scroll.isScrolling)
        #expect(scroll.geometryChanged(from: list(524, content: 1000), to: list(524, content: 1040), now: now) == .realign(againLater: false))
    }

    @Test("动画走着时用户往上翻:立刻停下、不再追,「回到最新」出来;只带出一两点的还照旧跟")
    func userTakesOverAGlide() {
        var scroll = ChatScrollFollow()
        let now = ContinuousClock.now
        scroll.glideBegan()
        scroll.glideInterrupted(from: 400, to: 300, distanceToEnd: 224, now: now)
        #expect(!scroll.isGliding && !scroll.follows && scroll.offersLatest && scroll.handIsOn(now: now))

        var resting = ChatScrollFollow()
        resting.glideBegan()
        resting.glideInterrupted(from: 400, to: 398, distanceToEnd: 126, now: now)
        #expect(!resting.isGliding && resting.follows)
    }

    // MARK: - 哪句算发出的话

    @Test("列表比原来多出一行、多的是一句人说的(打字、语音):记下它、开始追;插在草稿前面的插话也算")
    func appendedInputIsHeldAtTop() {
        var scroll = scrolledAway()
        scroll.messagesChanged(from: [said(1), replied(2)], to: [said(1), replied(2), said(3, .voice)])
        #expect(scroll.sentID == 3)
        #expect(scroll.follows)

        scroll.messagesChanged(from: [said(3), replied(4)], to: [said(3), said(5), replied(4)])
        #expect(scroll.sentID == 5)
        #expect(scroll.follows)
    }

    @Test("发出的话插在流式草稿前面、同一拍草稿又长了一截:仍算发出的话(它后面只可能是草稿)")
    func interjectionBeforeAGrowingDraftStillCounts() {
        var scroll = scrolledAway()
        let half = message(4, .assistant("写到一半"))
        let longer = message(4, .assistant("写到一半,又长了"))
        scroll.messagesChanged(from: [said(1), replied(2), replied(3), half], to: [said(1), replied(2), replied(3), said(5), longer])
        #expect(scroll.sentID == 5)
        #expect(scroll.follows)
    }

    @Test("一回填进来好几行不算发出的话;只有一句的空对话、只来这一句才算")
    func backfillIsNotASentInput() {
        var backfilled = ChatScrollFollow()
        backfilled.messagesChanged(from: [], to: [said(1), replied(2), said(3), replied(4)])
        #expect(backfilled.sentID == nil)
        backfilled.messagesChanged(from: [], to: [said(1), replied(2)])
        #expect(backfilled.sentID == nil)

        var first = ChatScrollFollow()
        first.messagesChanged(from: [], to: [said(1)])
        #expect(first.sentID == 1)
    }

    @Test("回复、工具调用、事件开的轮(定时、Webhook、任务结果)不算发出的话:不换记着的那句。它后面有了别的块就不再是最后一块,视图不再给它留白")
    func eventsAndRepliesDoNotCount() {
        let history = [said(1), replied(2)]
        var scroll = ChatScrollFollow()
        scroll.messagesChanged(from: [], to: [said(1)])
        scroll.messagesChanged(from: [said(1)], to: history)
        #expect(scroll.sentID == 1)

        let withEvent = history + [message(3, .eventLabel("定时 · 喝水", .schedule)), replied(4)]
        scroll.messagesChanged(from: history, to: withEvent)
        #expect(scroll.sentID == 1)
        #expect(ChatTurns.blocks(messages: withEvent, isRunning: false).last?.firstID != 1)
    }

    @Test("重新开始:记着的那句忘掉,列表回到最末")
    func restartForgetsTheSentInput() {
        let history = [said(1), replied(2)]
        var scroll = scrolledAway()
        scroll.messagesChanged(from: history, to: history + [said(3)])
        #expect(scroll.sentID == 3)
        #expect(scroll.follows)
        scroll.geometryChanged(from: list(524, content: 1000), to: list(524, content: 1040), now: .now) // 回复在写,跟到底
        #expect(scroll.geometryChanged(from: list(564, content: 1040), to: list(300, content: 1040), now: .now) == .userMoved)
        #expect(!scroll.follows)
        scroll.messagesChanged(from: history + [said(3)], to: [message(9, .notice("已重新开始"))])
        #expect(scroll.sentID == nil)
        #expect(scroll.follows)
    }

    @Test("同一场对话里行还在(只是内容变了、多了一行):不算换对话")
    func sameConversationIsNotAnotherConversation() {
        var scroll = scrolledAway()
        let history = [said(1), replied(2)]
        let longer = message(2, .assistant("回。又写长了"))
        scroll.messagesChanged(from: history, to: [said(1), longer])
        #expect(!scroll.follows)
    }

    @Test("换了对话后行号从头再排:同一个号是另一句,不能当成还记着;哪怕新对话正好多一行、末尾正是一句人话,也不算刚发出")
    func rowNumbersRestartInAnotherConversation() {
        let current = [said(1), replied(2)]
        var scroll = ChatScrollFollow()
        scroll.messagesChanged(from: [], to: [said(1)])
        scroll.messagesChanged(from: [said(1)], to: current)
        #expect(scroll.sentID == 1)

        let other = [message(1, .user("旧对话的第一句", .text)), message(2, .assistant("旧对话的回复。"))]
        scroll.messagesChanged(from: current, to: other)
        #expect(scroll.sentID == nil)

        scroll.messagesChanged(from: [], to: [said(1)])
        let oneLonger = other + [message(3, .user("旧对话的最后一句", .text), mark: .pending)]
        scroll.messagesChanged(from: current, to: oneLonger)
        #expect(scroll.sentID == nil)
    }

    @Test("翻上去之后直接发出下一句:重新追。之前那一回翻动还没收尾(停着的时候没有后来的变化替它收尾),不能把它翻回去")
    func sendingWhileAwayFollowsAgainEvenWithAnOpenGesture() {
        var scroll = scrolledAway()
        #expect(scroll.isScrolling)
        scroll.messagesChanged(from: [said(1), replied(2)], to: [said(1), replied(2), said(3)])
        #expect(scroll.follows)
        #expect(scroll.geometryChanged(from: list(200, content: 1000), to: list(200, content: 1040), now: .now) == .realign(againLater: false))
        #expect(scroll.follows)
    }

    @Test("切回旧对话、重新开始(整份换掉):照窗口刚打开那样停在最末——上一场里翻离底部不算数;也不算发出的话")
    func anotherConversationFollowsAgain() {
        var scroll = scrolledAway()
        let other = [message(1, .user("旧对话的第一句", .text)), message(2, .assistant("旧对话的回复。"))]
        scroll.messagesChanged(from: [said(1), replied(2)], to: other)
        #expect(scroll.follows)
        #expect(scroll.sentID == nil)

        var restarted = scrolledAway() // 重新开始先把列表清空
        restarted.messagesChanged(from: [said(1), replied(2)], to: [])
        #expect(restarted.follows)
    }

    @Test("发出的话上屏的同一拍,前面正在跑的工具调用落定了(同一行的内容变了):仍算发出的话")
    func toolSettlingInTheSameFrameStillCounts() {
        var scroll = scrolledAway()
        let running = message(2, .tool(callID: "c1", name: "读文件", summary: "", status: .running))
        let settled = message(2, .tool(callID: "c1", name: "读文件", summary: "读了 12 行", status: .ok("")))
        let draft = message(4, .assistant("写到一半"))
        scroll.messagesChanged(from: [said(1), running, draft], to: [said(1), settled, said(3), draft])
        #expect(scroll.sentID == 3)
        #expect(scroll.follows)
    }

    // MARK: - 认是谁动的

    @Test("回复在写、没人碰列表:每长一拍就回到最末;自己滚过去的那一拍不再补")
    func streamingReplyKeepsTheEndInReach() {
        var scroll = ChatScrollFollow()
        let now = ContinuousClock.now
        #expect(scroll.geometryChanged(from: list(524, content: 1000), to: list(524, content: 1020), now: now) == .realign(againLater: false))
        scroll.noteScrollRequested()
        #expect(scroll.geometryChanged(from: list(524, content: 1020), to: list(544, content: 1020), now: now) == .none)
        #expect(scroll.follows)
    }

    @Test("窗口刚建好、几何还没量过的那一拍不算用户")
    func firstTickIsNotTheUser() {
        var scroll = ChatScrollFollow()
        let unmeasured = ScrollGeometry(contentOffset: CGPoint(x: 0, y: 0), contentSize: CGSize(width: 0, height: 0),
                                        contentInsets: EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0),
                                        containerSize: CGSize(width: 0, height: 0))
        #expect(scroll.geometryChanged(from: unmeasured, to: list(-64, content: 614), now: .now) == .realign(againLater: true))
        #expect(scroll.follows)
    }

    @Test("用户的手还搭在列表上(一会儿之内挪过):手在的时候视图不让列表自己滚;停下之后不算")
    func handOnTheList() {
        var scroll = ChatScrollFollow()
        let now = ContinuousClock.now
        // 回复在写的时候慢慢往上拖:每来一个增量之间只拖得出几点
        #expect(scroll.geometryChanged(from: list(524, content: 1000), to: list(518, content: 1000), now: now) == .userMoved)
        #expect(scroll.handIsOn(now: now + .milliseconds(50)))
        #expect(scroll.geometryChanged(from: list(518, content: 1000), to: list(518, content: 1040), now: now + .milliseconds(60)) == .none)
        #expect(scroll.geometryChanged(from: list(518, content: 1040), to: list(512, content: 1040), now: now + .milliseconds(120)) == .userMoved)
        #expect(scroll.geometryChanged(from: list(512, content: 1040), to: list(505, content: 1080), now: now + .milliseconds(180)) == .userMoved)
        // 从底部算起离开 24 点,超过一行字:翻走了。手还搭着,接着写也不拽
        #expect(scroll.geometryChanged(from: list(505, content: 1080), to: list(500, content: 1100), now: now + .milliseconds(240)) == .userMoved)
        #expect(!scroll.follows)
        #expect(scroll.handIsOn(now: now + .milliseconds(300)))
        #expect(scroll.geometryChanged(from: list(500, content: 1100), to: list(500, content: 1120), now: now + .milliseconds(320)) == .none)
        #expect(!scroll.handIsOn(now: now + .seconds(1)))
    }

    @Test("点开一轮的过程、一个工具组、一张任务卡:列表停住,展开的内容出现在组头下面;全收起来之后接着追")
    func openingHistoryHoldsTheListUntilItIsAllClosedAgain() {
        let now = ContinuousClock.now
        let atEnd = list(524, content: 1000)
        var scroll = ChatScrollFollow()
        scroll.historyOpened("turn-1")
        #expect(!scroll.follows)
        #expect(scroll.geometryChanged(from: atEnd, to: list(524, content: 1400), now: now) == .none) // 展开:内容长了 400 点
        #expect(scroll.geometryChanged(from: list(524, content: 1400), to: atEnd, now: now + .seconds(1)) == .none) // 收起:落回最末
        scroll.historyClosed("turn-1")
        #expect(scroll.follows)

        // 看的过程里回复来了、之后收起:离最末还差一截(新写的那段),回到最末
        var late = ChatScrollFollow()
        late.historyOpened("turn-1")
        #expect(late.geometryChanged(from: atEnd, to: list(524, content: 1400), now: now) == .none)
        #expect(late.geometryChanged(from: list(524, content: 1400), to: list(524, content: 1440), now: now + .seconds(1)) == .none)
        late.historyClosed("turn-1")
        #expect(late.follows)
        #expect(late.geometryChanged(from: list(524, content: 1440), to: list(524, content: 1040), now: now + .seconds(2)) == .realign(againLater: false))
    }

    @Test("收起有动画时内容一路在缩:走完之前不补,免得把点的那一处顶走;走完还没到底的照常回到最末")
    func foldingDoesNotJump() {
        let now = ContinuousClock.now
        var scroll = ChatScrollFollow()
        scroll.historyOpened("task-1")
        scroll.historyClosed("task-1", foldingUntil: now + .milliseconds(200))
        #expect(scroll.follows && scroll.isFolding(now: now))
        #expect(scroll.geometryChanged(from: list(524, content: 1400), to: list(524, content: 1300), now: now + .milliseconds(50)) == .afterFold)
        #expect(scroll.geometryChanged(from: list(524, content: 1300), to: list(524, content: 1000), now: now + .milliseconds(190)) == .none) // 收完正好在最末
        #expect(!scroll.isFolding(now: now + .milliseconds(200)))
        let later = scroll.geometryChanged(from: list(524, content: 1000), to: list(524, content: 1040), now: now + .milliseconds(300))
        #expect(later == .realign(againLater: false))
    }

    @Test("收起一张任务卡:里面点开着的步骤跟着看不见了,一起算收起,接着追;别的卡里点开的不算")
    func closingACardClosesWhatIsInside() {
        var scroll = ChatScrollFollow()
        scroll.historyOpened("task-1")
        scroll.historyOpened("task-1/step-3")
        scroll.historyClosed("task-1")
        #expect(scroll.follows)
        scroll.historyOpened("task-1")
        scroll.historyOpened("task-10/step-3")
        scroll.historyClosed("task-1")
        #expect(!scroll.follows)
    }

    @Test("点开的过程还没全收起来(一轮里还开着一个工具组):不追;全收起来才追")
    func historyCountsEverythingTheUserOpened() {
        var scroll = ChatScrollFollow()
        scroll.historyOpened("turn-1")
        scroll.historyOpened("group-5")
        scroll.historyClosed("turn-1")
        #expect(!scroll.follows)
        scroll.historyClosed("group-5")
        #expect(scroll.follows)
    }

    @Test("正在跑的那一轮里点开一个工具组,这一轮跑完、过程自动收起:替它报的收起让列表接着追;漏不掉的记号也不碍事")
    func groupsClosedOnBehalfResumeFollowing() {
        var running = ChatScrollFollow()
        running.historyOpened("group-5")
        #expect(!running.follows)
        running.historyClosed("group-5") // 跑完自动收起时视图替它报的
        #expect(running.follows)

        // 翻着的时候点开过一个组、一直没收,后来翻回了底部,又点开一轮、收起:照样接着追
        var stale = scrolledAway()
        stale.historyOpened("group-5")
        #expect(stale.geometryChanged(from: list(200, content: 1000), to: list(524, content: 1000), now: .now) == .userMoved)
        #expect(stale.follows)
        stale.historyOpened("turn-3")
        #expect(!stale.follows)
        stale.historyClosed("turn-3")
        stale.historyClosed("group-5")
        #expect(stale.follows)
    }

    @Test("看的过程里回复来了(列表离最末很远,但不是用户翻的):用户只轻拨几点,收起之后照样接着追;自己翻出一行字之外才不追")
    func nudgingWhileReadingDoesNotCancelTheReturn() {
        let now = ContinuousClock.now
        var scroll = ChatScrollFollow()
        scroll.historyOpened("turn-1")
        #expect(scroll.geometryChanged(from: list(524, content: 1000), to: list(524, content: 1400), now: now) == .none) // 点开:长了 400 点
        #expect(scroll.geometryChanged(from: list(524, content: 1400), to: list(524, content: 1600), now: now + .milliseconds(50)) == .none) // 回复来了:又长 200 点
        #expect(scroll.geometryChanged(from: list(524, content: 1600), to: list(522, content: 1600), now: now + .milliseconds(100)) == .userMoved)
        scroll.historyClosed("turn-1")
        #expect(scroll.follows)
        // 收起:短回 400 点,离最末还有 202 点:回到最末
        #expect(scroll.geometryChanged(from: list(522, content: 1600), to: list(522, content: 1200), now: now + .seconds(1)) == .realign(againLater: false))
    }

    @Test("换了一场对话交回真,别的变化交回假")
    func reportsWhetherTheConversationChanged() {
        var scroll = ChatScrollFollow()
        #expect(scroll.messagesChanged(from: [said(1), replied(2)], to: [said(1), replied(2), said(3)]) == false)
        #expect(scroll.messagesChanged(from: [said(1), replied(2), said(3)], to: [message(1, .user("旧对话的第一句", .text))]) == true)
    }

    @Test("点开之后往上翻走了:收起也不追;点开之前就已经翻离底部的,收起也不追")
    func scrollingAwayWhileReadingHistoryCancelsTheReturn() {
        let now = ContinuousClock.now
        let atEnd = list(524, content: 1000)
        var reading = ChatScrollFollow()
        reading.historyOpened("turn-1")
        #expect(reading.geometryChanged(from: atEnd, to: list(524, content: 1400), now: now) == .none)
        #expect(reading.geometryChanged(from: list(524, content: 1400), to: list(124, content: 1400), now: now) == .userMoved)
        reading.historyClosed("turn-1")
        #expect(!reading.follows)
        #expect(reading.geometryChanged(from: list(124, content: 1400), to: list(124, content: 1000), now: now + .milliseconds(500)) == .none)
        #expect(!reading.follows)

        var away = scrolledAway()
        away.historyOpened("turn-1")
        away.historyClosed("turn-1")
        #expect(!away.follows)
    }

    @Test("内容自己变短把列表带到最末(后台那一轮跑完、过程自动收起;撤走草稿):不算翻回了底部,接着写也不拽")
    func shrinkingContentDoesNotBringAReaderAlong() {
        let now = ContinuousClock.now
        var scroll = scrolledAway()
        // 手停了很久:来一拍内容变化,替那一回翻动收尾
        #expect(scroll.geometryChanged(from: list(200, content: 1000), to: list(200, content: 1500), now: now + .seconds(1)) == .none)
        #expect(!scroll.follows)
        // 离最末 824 点;上面的内容短了 900 点,列表越过底,被系统拉回最末
        #expect(scroll.geometryChanged(from: list(200, content: 1500), to: list(200, content: 600), now: now + .seconds(2)) == .none)
        #expect(scroll.geometryChanged(from: list(200, content: 600), to: list(124, content: 600), now: now + .seconds(2)) == .none)
        #expect(!scroll.follows)
        #expect(scroll.geometryChanged(from: list(124, content: 600), to: list(124, content: 660), now: now + .seconds(3)) == .none)
        #expect(!scroll.follows)

        // 手搭着往上翻的时候,上面的内容正好短了一截、列表落在最末(没被系统拉动):这一回是从「不追」开始的,照旧不追
        var touching = ChatScrollFollow()
        #expect(touching.geometryChanged(from: list(524, content: 1000), to: list(300, content: 1000), now: now) == .userMoved)
        #expect(!touching.follows)
        #expect(touching.geometryChanged(from: list(300, content: 1000), to: list(300, content: 776), now: now + .milliseconds(50)) == .none)
        #expect(touching.geometryChanged(from: list(300, content: 776), to: list(280, content: 776), now: now + .milliseconds(100)) == .userMoved)
        #expect(!touching.follows)
        #expect(touching.geometryChanged(from: list(280, content: 776), to: list(280, content: 800), now: now + .milliseconds(600)) == .none)
        #expect(!touching.follows)
    }

    @Test("用户往上翻:不补、不追,回复接着写也不拽回去;翻回底部再追")
    func scrollingAwayStopsFollowingUntilBackAtTheEnd() {
        var scroll = ChatScrollFollow()
        let now = ContinuousClock.now
        #expect(scroll.geometryChanged(from: list(524, content: 1000), to: list(200, content: 1000), now: now) == .userMoved)
        #expect(!scroll.follows)
        // 手还在(没到 400 毫秒):不补
        #expect(scroll.geometryChanged(from: list(200, content: 1000), to: list(200, content: 1200), now: now + .milliseconds(100)) == .none)
        // 手走了很久,回复还在写:照样不拽回去
        #expect(scroll.geometryChanged(from: list(200, content: 1200), to: list(200, content: 1220), now: now + .seconds(1)) == .none)
        #expect(!scroll.follows)
        #expect(!scroll.isScrolling)

        let back = now + .seconds(2)
        #expect(scroll.geometryChanged(from: list(200, content: 1220), to: list(744, content: 1220), now: back) == .userMoved)
        #expect(scroll.follows)
        // 翻回底部之后停着没动、回复又写长了:补一下
        let later = back + .milliseconds(500)
        #expect(scroll.geometryChanged(from: list(744, content: 1220), to: list(744, content: 1240), now: later) == .catchUp)
        #expect(scroll.follows)
    }

    @Test("从不追开始翻:回到底部才接着追,并从那一刻起按「从追开始的」算")
    func awayUntilBackAtTheEnd() {
        var scroll = scrolledAway()
        let now = ContinuousClock.now
        // 往下翻了一段,还没到底:不追
        #expect(scroll.geometryChanged(from: list(200, content: 1000), to: list(350, content: 1000), now: now + .milliseconds(50)) == .userMoved)
        #expect(!scroll.follows)
        // 回到底部:接着追
        #expect(scroll.geometryChanged(from: list(350, content: 1000), to: list(524, content: 1000), now: now + .milliseconds(100)) == .userMoved)
        #expect(scroll.follows)
        // 从底部又上去 19 点:还在一行字之内;再往上就离开
        #expect(scroll.geometryChanged(from: list(524, content: 1000), to: list(505, content: 1000), now: now + .milliseconds(150)) == .userMoved)
        #expect(scroll.follows)
        #expect(scroll.geometryChanged(from: list(505, content: 1000), to: list(484, content: 1000), now: now + .milliseconds(200)) == .userMoved)
        #expect(!scroll.follows)
    }

    @Test("手指搭在列表上没怎么动、回复在写:手还在时不补,停下一会儿之后补一下;翻出一行字之外的就不补")
    func restingFingerLetsTheListCatchUp() {
        let now = ContinuousClock.now
        var scroll = ChatScrollFollow()
        #expect(scroll.geometryChanged(from: list(524, content: 1000), to: list(523, content: 1000), now: now) == .userMoved) // 带出 1 点
        #expect(scroll.geometryChanged(from: list(523, content: 1000), to: list(523, content: 1060), now: now + .milliseconds(100)) == .none)
        #expect(scroll.isScrolling)
        #expect(scroll.geometryChanged(from: list(523, content: 1060), to: list(523, content: 1100), now: now + .milliseconds(450)) == .catchUp)
        #expect(scroll.follows)
        #expect(!scroll.isScrolling)

        // 带出 19 点停下:还在一行字之内,补
        var nudge = ChatScrollFollow()
        #expect(nudge.geometryChanged(from: list(524, content: 1000), to: list(505, content: 1000), now: now) == .userMoved)
        #expect(nudge.geometryChanged(from: list(505, content: 1000), to: list(505, content: 1000), now: now + .milliseconds(450)) == .catchUp)
        #expect(nudge.follows)

        // 翻出 60 点停下:离开底部,不补
        var away = ChatScrollFollow()
        #expect(away.geometryChanged(from: list(524, content: 1000), to: list(464, content: 1000), now: now) == .userMoved)
        #expect(away.geometryChanged(from: list(464, content: 1000), to: list(464, content: 1100), now: now + .milliseconds(450)) == .none)
        #expect(!away.follows)
        #expect(!away.isScrolling)
    }

    @Test("在底部往下拨一下弹回去(回弹):回弹之后马上往上轻拨,不算翻远")
    func bounceBackAtTheEndDoesNotTurnIntoLeaving() {
        var scroll = ChatScrollFollow()
        let now = ContinuousClock.now
        let atEnd = list(524, content: 1000)
        #expect(scroll.geometryChanged(from: atEnd, to: list(544, content: 1000), now: now) == .userMoved) // 越过底 20 点
        // 越过底之后的几拍是系统在弹:不算用户,但把这一回的起点挪回底部
        #expect(scroll.geometryChanged(from: list(544, content: 1000), to: list(564, content: 1000), now: now + .milliseconds(8)) == .none)
        #expect(scroll.geometryChanged(from: list(564, content: 1000), to: list(552, content: 1000), now: now + .milliseconds(16)) == .none)
        #expect(scroll.geometryChanged(from: list(552, content: 1000), to: atEnd, now: now + .milliseconds(24)) == .none)
        #expect(scroll.geometryChanged(from: atEnd, to: list(514, content: 1000), now: now + .milliseconds(60)) == .userMoved)
        #expect(scroll.follows)
        #expect(scroll.geometryChanged(from: list(514, content: 1000), to: list(514, content: 1020), now: now + .milliseconds(520)) == .catchUp)
    }

    @Test("让列表滚那一下没挪动(已经在底):它遮不住用户接下来往上翻的那一拍")
    func unusedScrollRequestDoesNotHideTheUsersFlick() {
        var scroll = ChatScrollFollow()
        scroll.noteScrollRequested()
        #expect(scroll.geometryChanged(from: list(524, content: 1000), to: list(200, content: 1000), now: .now) == .userMoved)
        #expect(!scroll.follows)
    }

    @Test("窗口拉高又拉回(探针量到的序列):系统自己挪的那几拍不算用户,拉回之后回到最末")
    func windowResizeIsTheSystemNotTheUser() {
        var scroll = ChatScrollFollow()
        let now = ContinuousClock.now
        let flat = list(903, content: 1379) // 停在底(1379 − 476)
        // 拉高 182 点:可视范围先变,内容后长(贴顶那一轮的留白跟着长),然后系统把越过底的列表拉回来
        #expect(scroll.geometryChanged(from: flat, to: list(903, content: 1379, container: 594), now: now) == .none)
        #expect(scroll.geometryChanged(from: list(903, content: 1379, container: 594), to: list(903, content: 1418, container: 594), now: now) == .none)
        #expect(scroll.geometryChanged(from: list(903, content: 1418, container: 594), to: list(760, content: 1418, container: 594), now: now) == .none)
        // 拉回:可视范围变矮,离最末远了 → 回到最末,过一会儿再看一眼
        let back = now + .seconds(1)
        #expect(scroll.geometryChanged(from: list(760, content: 1418, container: 594), to: list(760, content: 1418), now: back) == .realign(againLater: true))
        scroll.noteScrollRequested()
        #expect(scroll.geometryChanged(from: list(760, content: 1418), to: list(942, content: 1418), now: back) == .none)
        // 留白缩回去,列表有一瞬越过底,系统又拉一次
        #expect(scroll.geometryChanged(from: list(942, content: 1418), to: list(942, content: 1379), now: back) == .none)
        #expect(scroll.geometryChanged(from: list(942, content: 1379), to: flat, now: back) == .none)
        #expect(scroll.follows)
        #expect(!scroll.isScrolling)
    }

    @Test("内容变短之后列表有一瞬越过底、被系统拉回来(切回旧对话之后):不算用户")
    func clampAfterShrinkingIsTheSystemNotTheUser() {
        var scroll = ChatScrollFollow()
        let now = ContinuousClock.now
        // 切回的对话内容换成了更长的;接着流式草稿把内容换短
        #expect(scroll.geometryChanged(from: list(524, content: 1000), to: list(524, content: 1500), now: now) == .realign(againLater: false))
        scroll.noteScrollRequested()
        #expect(scroll.geometryChanged(from: list(524, content: 1500), to: list(1024, content: 1500), now: now) == .none)
        #expect(scroll.geometryChanged(from: list(1024, content: 1500), to: list(1024, content: 900), now: now) == .none)
        #expect(scroll.geometryChanged(from: list(1024, content: 900), to: list(424, content: 900), now: now) == .none)
        #expect(scroll.geometryChanged(from: list(424, content: 900), to: list(424, content: 1000), now: now) == .realign(againLater: false))
        #expect(scroll.follows)
        #expect(!scroll.isScrolling)
    }

    @Test("窗口重新出现:回到最末")
    func reappearingFollowsAgain() {
        var scroll = scrolledAway()
        scroll.reappeared()
        #expect(scroll.follows)
    }

    // MARK: - 在不在底

    @Test("在不在底:内容的末尾(连底部那道空)落在可视范围里才算;差半个点到一个点容得下,差一整道空不算")
    func atBottomLeavesRoomForRounding() {
        func atEnd(content: CGFloat, offset: CGFloat) -> Bool { ChatScrollFollow.atBottom(list(offset, content: content)) }
        #expect(atEnd(content: 482, offset: 6)) // 到底:6 + 64 + 412 = 482
        #expect(atEnd(content: 482.5, offset: 6)) // 差半个点
        #expect(!atEnd(content: 492, offset: 6)) // 差一整道空(10 点)
        #expect(atEnd(content: 300, offset: -64)) // 内容不满一屏,停在顶上
    }
}
