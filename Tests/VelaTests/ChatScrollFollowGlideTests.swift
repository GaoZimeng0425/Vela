import SwiftUI
import Testing
@testable import Session
@testable import Vela

/// 同一套判定里与滚动动画有关的两样:发出的那一行换了身份、动画走着的那几拍
extension ChatScrollFollowTests {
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
        let held = message(-1, .user("带图的一句", .text), mark: .unsent)
        _ = scroll.messagesChanged(from: before, to: before + [held])
        _ = scroll.messagesChanged(from: before + [held], to: before)
        _ = scroll.messagesChanged(from: before, to: before + [words(9)])
        #expect(scroll.sentChange == .none)
        #expect(scroll.sentID == 9)
        // 之后再发一句一样的,照常是新发的
        _ = scroll.messagesChanged(from: before + [words(9)], to: before + [words(9), words(10)])
        #expect(scroll.sentChange == .sent(10))
    }

    @Test("发送被拒、备料行撤掉后原样重发:照常是新发的一句", arguments: [[], [1, 2]])
    func resendingAfterRejectionIsSentAgain(history: [Int]) {
        var scroll = ChatScrollFollow()
        let before = history.map { replied($0) }
        _ = scroll.messagesChanged(from: before, to: before + [words(-1)])
        _ = scroll.messagesChanged(from: before + [words(-1)], to: before)
        _ = scroll.messagesChanged(from: before, to: before + [words(-2)])
        #expect(scroll.sentChange == .sent(-2))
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
}
