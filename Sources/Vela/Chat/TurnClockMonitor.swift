import Combine
import Foundation
import Session

/// 各轮计时的共享对象(ADR-0036 留给第 4 步的注意 ③):「已工作 N 秒」的计时原来是对话窗口的视图状态,
/// 窗口没开就量不到;现在由组装根持有一份,订阅消息列表的变化、合并到下一拍再 track,对话窗口与远程适配器
/// 读同一份,两边的组头才对得上。
///
/// 窗口原来两条 onChange 的语义(「正在跑」变了才允许给没表的轮起表,只是行变了不许)合并成一条:
/// 一拍里用「上一拍的 isRunning 与这一拍不同」当 ``TurnClocks/track(runningTurnID:now:allowStart:)`` 的 allowStart。
/// 除了各轮用了几秒,还交得出正在跑那一轮的起跑时刻(契约 `TurnHeader.started_at_ms`:Mac 看着它开跑的才有,
/// 回填的历史量不到,是 0)。``trackWithFeed()`` 同步 track 一次,远程适配器读行之前先调它——读到的要是
/// track 之后的值;重复调不重账(track 对同一状态是空操作)。
@MainActor
final class TurnClockMonitor: ObservableObject {
    private var clocks = TurnClocks()
    /// 上一次 track 时的「正在跑」:与这一拍不同才允许起一张新表
    private var lastIsRunning = false
    private var subscription: AnyCancellable?
    /// 这一拍已排过 track,不再排
    private var beatScheduled = false
    /// 看着的那条消息列表(weak:列表归组装根所有)
    private weak var feed: ChatFeed?
    /// 列表现在跟的那一场对话:换了一场就清账(行号从头排,上一场记下的轮号会被这一场同号的轮撞上)
    private var conversationID: String?
    private let now: () -> Date

    /// - Parameter now: 时刻的注入口(测试拨表)
    init(now: @escaping () -> Date = Date.init) {
        self.now = now
    }

    // 退订不用手写:AnyCancellable 消失时自己 cancel

    /// 开始看着一条消息列表(组装根接线)。换一条先停旧的:记下这一场的对话编号,上一场的计时账
    /// 在下一次 track 时清掉(读行之前都会先 track,读不到上一场的账)
    func observe(_ feed: ChatFeed) {
        subscription?.cancel()
        subscription = nil
        beatScheduled = false
        lastIsRunning = feed.isRunning
        conversationID = feed.conversationID
        self.feed = feed
        subscription = feed.objectWillChange.sink { [weak self] _ in self?.scheduleTrack() }
    }

    /// 列表变了一拍:合并到下一拍再 track(同一拍几次改动只算一次)
    private func scheduleTrack() {
        guard !beatScheduled else { return }
        beatScheduled = true
        Task { @MainActor [weak self] in
            self?.beatScheduled = false
            self?.trackWithFeed()
        }
    }

    /// 按眼前的消息列表 track 一次。没有看着的列表就不动;眼前没有正在跑的轮就只结账
    func trackWithFeed() {
        guard let feed else { return }
        // 换了一场对话:上一场的账不留给这一场(同号的轮会冒用上一场的时长)
        if feed.conversationID != conversationID {
            conversationID = feed.conversationID
            clocks = TurnClocks()
        }
        track(runningTurnID: ChatTurns.runningTurnID(messages: feed.messages, isRunning: feed.isRunning),
              isRunning: feed.isRunning)
    }

    /// 这一轮用了几秒(转发 ``TurnClocks``:落了账的用账上的;刚跑完、账还没结的那一帧按此刻现算)
    func workedSeconds(of turnID: Int, isLive: Bool, now: Date) -> TimeInterval? {
        clocks.workedSeconds(of: turnID, isLive: isLive, now: now)
    }

    /// 正在跑的那一轮的起跑时刻(epoch 毫秒);不是正在跑的那一轮、或没起表,是 0(量不到)
    func startedAtMs(of turnID: Int) -> Int64 {
        guard let running = clocks.running, running.firstID == turnID else { return 0 }
        return Int64((running.startedAt.timeIntervalSince1970 * 1000).rounded())
    }

    /// track 一次:开跑的判定按 isRunning 的翻转(窗口两条 onChange 的合并语义)。
    /// 状态变了报一声(objectWillChange),不过窗口没有订阅它:窗口在列表变化的那一拍自己重画,组头文字按渲染时刻算——
    /// 先结了账的读账上的,没结的按正在跑的现算(ChatTurns.workedSeconds),两种次序都是对的
    private func track(runningTurnID: Int?, isRunning: Bool) {
        let allowStart = lastIsRunning != isRunning
        lastIsRunning = isRunning
        let before = clocks
        clocks.track(runningTurnID: runningTurnID, now: now(), allowStart: allowStart)
        if clocks != before { objectWillChange.send() }
    }
}
