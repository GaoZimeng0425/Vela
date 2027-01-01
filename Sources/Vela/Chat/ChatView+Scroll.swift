import Session
import StatusSurface
import SwiftUI

// 对话窗口列表的滚动:接 ChatScrollFollow(该不该滚)与 ScrollGlide(用户引起的那两种怎么走)
extension ChatView {
    /// 发出的那句话的这一轮(得是列表的最后一块)底下至少留多高:可视范围的高减去底部那道空(连同审批卡高出来的)。别的块不留(nil)
    func room(underSentTurn turn: ChatTurns.Turn, in blocks: [ChatTurns.Block]) -> CGFloat? {
        guard turn.firstID == blocks.last?.firstID, sentTurnIsLast(in: blocks) else { return nil }
        return max(0, listHeight - listBottomGap)
    }

    /// 记着的那一轮是不是列表的最后一块。只有这时留得出那份高:后面还有别的块的话,留白落不到它底下。
    /// 记着的是临时行(号是负的)、列表里已经没有它了:它刚换成真的那一行,内容变化的通知还没到。这一拍最后一块照样留着,
    /// 不然内容先矮一截,列表被系统拉回来、认成用户往上翻
    func sentTurnIsLast(in blocks: [ChatTurns.Block]) -> Bool {
        Self.isLast(sent: sentTurnID, among: blocks.map(\.firstID))
    }

    /// `ids` 是各块第一行的号
    static func isLast(sent: Int?, among ids: [Int?]) -> Bool {
        guard let sent, let last = ids.last else { return false }
        return last == sent || (sent < 0 && !ids.contains(sent))
    }

    /// 列表的内容变了:记下发出的话,发出的走一段动画,别的瞬时跟底。交回「换了一场对话」
    func followMessages(from old: [ChatFeed.Message], to new: [ChatFeed.Message], proxy: ScrollViewProxy) -> Bool {
        let switched = scrollScratch.follow.messagesChanged(from: old, to: new)
        if switched { stopGlide() }
        // 贴顶的那一句换了才动视图状态(列表要重排);没换不惊动视图
        if sentTurnID != scrollScratch.follow.sentID { sentTurnID = scrollScratch.follow.sentID }
        switch scrollScratch.follow.sentChange {
        case .none: break
        case .sent(let id): _ = glide(entering: id, proxy: proxy)
        case .renamed(let old, let new): scrollScratch.glide.entrance.rename(from: old, to: new)
        }
        scrollToTarget(proxy)
        return switched
    }

    /// 回到该在的位置:列表的最末对到可视范围的底部(发出的话为什么这样就贴在顶上,见 room(underSentTurn:in:))。
    /// 不追时、用户的手还搭在列表上时什么都不做(见 ChatScrollFollow.handIsOn);动画走着时也不做,它自己会走到新的最末。
    /// 不加动画:流式每个增量都滚,动画会抖
    func scrollToTarget(_ proxy: ScrollViewProxy) {
        let follow = scrollScratch.follow
        guard follow.follows, !follow.isGliding, !follow.handIsOn(now: .now) else { return }
        guard !follow.isFolding(now: .now) else { return correctWhenSettled(proxy) }
        scrollScratch.follow.noteScrollRequested() // 接下来那一拍是它自己滚过去的结果,别当成用户挪的
        proxy.scrollTo(Self.listEndID, anchor: .bottom)
    }

    /// 走一段到最末。走不了(减少动态效果、窗口不在屏上)交回假
    private func glide(entering id: Int?, proxy: ScrollViewProxy) -> Bool {
        let scratch = scrollScratch
        scratch.jumpTask?.cancel() // 正跳向某一句时发出一句、点「回到最新」:改走这一段
        scratch.rail.destination = nil
        let started = scratch.glide.start(entering: id, shouldContinue: { scratch.follow.follows }) { ending in
            switch ending {
            case .arrived:
                scratch.follow.glideEnded(now: .now)
                scrollToTarget(proxy)
                correctWhenSettled(proxy) // 一步跳过一大段没排过的行时高度估不准,到位之后再看一眼
            case .userTookOver(let from, let to, let distance):
                scratch.follow.glideInterrupted(from: from, to: to, distanceToEnd: distance, now: .now)
                correctWhenSettled(proxy, walking: true) // 没翻出一行字的:手离开之后接着走到底,不停在半路
            }
        }
        // 走不了的也要交回:上一段可能正走着,start 已经把它停了
        if started { scratch.follow.glideBegan() } else { scratch.follow.glideEnded(now: .now) }
        return started
    }

    /// 动画作废(换了一场对话、窗口重新出现)
    func stopGlide() {
        scrollScratch.rail.hovered = nil // 这一列要换了:鼠标停着的那一条不带过去
        haltGlide()
    }

    /// 只停下正在走的那一程
    func haltGlide() {
        scrollScratch.jumpTask?.cancel()
        scrollScratch.rail.destination = nil
        scrollScratch.glide.cancel()
        scrollScratch.follow.glideEnded(now: .now)
    }

    /// 「回到最新」那一层:点它走到最末、重新跟着走
    func latestLayer(_ card: Anchor<CGRect>?, proxy: ScrollViewProxy) -> some View {
        LatestButtonLayer(offer: scrollScratch.latest, card: card, coverOverhang: coverOverhang, listHeight: listHeight) {
            scrollScratch.follow.latestRequested()
            guard !glide(entering: nil, proxy: proxy) else { return }
            scrollToTarget(proxy)
            correctWhenSettled(proxy)
        } returnFocus: {
            input.focusToken += 1
        }
    }

    /// 滚到底时,最后一条消息底下留多少:与输入卡片(盖着时是审批卡)之间一道空;出着胶囊时再让开它,不让它压在字上
    var listBottomGap: CGFloat {
        let isShown = (todoCapsule?.openCount ?? 0) > 0 || scheduleCapsule?.entries.isEmpty == false || memoryCapsule != nil
        let capsule = isShown && coverOverhang == 0 ? ChatStyle.controlHeight + DesignTokens.Spacing.sm : 0
        return Self.listBottomInset + capsule + coverOverhang
    }

    /// 待办、定时、记忆胶囊那一层(输入卡片顶边上方、左缘对齐;没接线的那一粒不出)
    func capsuleLayer(_ card: Anchor<CGRect>?) -> some View {
        ComposerCapsuleLayer(todo: todoCapsule, schedule: scheduleCapsule, memory: memoryCapsule, card: card,
                             coverOverhang: coverOverhang, listHeight: listHeight)
    }

    /// 列表的几何变了一拍:谁动的、该不该补由 ChatScrollFollow.geometryChanged 定,这里只照做
    func geometryChanged(from old: ScrollGeometry, to new: ScrollGeometry, proxy: ScrollViewProxy) {
        if listHeight != new.containerSize.height { listHeight = new.containerSize.height }
        scrollScratch.atEnd = ChatScrollFollow.atBottom(new)
        scrollScratch.rail.setNeedsUpdate()
        switch scrollScratch.follow.geometryChanged(from: old, to: new, now: .now) {
        case .none, .userMoved:
            break
        case .catchUp, .realign(againLater: false):
            scrollToTarget(proxy)
        case .realign(againLater: true):
            scrollToTarget(proxy)
            correctWhenSettled(proxy)
        case .afterFold:
            correctWhenSettled(proxy)
        }
        adjustHistory(new)
    }

    /// 等这么多眼(每眼 150 毫秒)手还没离开、开合还没走完,就不再等
    private static var settleLooks: Int { 100 }

    /// 过一会儿再看一眼,两种用处。窗口大小变了之后,系统后面还有几拍自己的更新;它们要是把列表带离了最末,几何那一拍不会补
    /// (认成系统的就不补)。动画被手打断、又没翻出一行字:没有几何变化会再来补。所以:还该跟、用户没在滚、还没到底,就再补一次。离屏出图里用不上它(去掉它 ChatWindowScrollTests
    /// 照样过),留着是防上屏才有的那几拍。只排一个,没触发之前不重复排。
    /// `walking`:补的时候走一段,不一步跳过去;记在账上,正等着的那一个检查读走
    private func correctWhenSettled(_ proxy: ScrollViewProxy, walking: Bool = false) {
        if walking { scrollScratch.walkWanted = true }
        guard !scrollScratch.settleCheckPending else { return }
        scrollScratch.settleCheckPending = true
        Task { @MainActor in
            // 点开的一处还在收的等它收完,手还搭着的等它离开
            for _ in 0..<Self.settleLooks {
                try? await Task.sleep(for: .milliseconds(150))
                let follow = scrollScratch.follow
                if !follow.isFolding(now: .now), !follow.handIsOn(now: .now) { break }
            }
            scrollScratch.settleCheckPending = false
            let walking = scrollScratch.walkWanted
            scrollScratch.walkWanted = false
            let follow = scrollScratch.follow
            // 动画走着(等的时候又发了一句):它自己会走到底,别重开一段把气泡进场掐掉
            guard follow.follows, !follow.isGliding, !follow.handIsOn(now: .now), !scrollScratch.atEnd else { return }
            if walking, glide(entering: nil, proxy: proxy) { return }
            scrollToTarget(proxy)
        }
    }
}

/// 对话窗口列表滚动的判定(ChatScrollFollow)和它旁边的零碎(见 ChatView.scrollScratch)。引用类型放进视图状态:
/// 用户滚动时每拍都在改它,放视图状态里整个列表每拍都要重算;视图只认「贴顶的是哪一句」那一个状态(followMessages)
@MainActor
final class ScrollScratch {
    var follow = ChatScrollFollow() {
        didSet {
            latest.update(follow.offersLatest)
            rail.setAtLatest(!follow.offersLatest)
        }
    }

    /// 「回到最新」出不出、指示条亮不亮最后一条:跟着 `follow` 走
    let latest = LatestOffer()
    let glide = ScrollGlide()
    /// 指示条认当前那一条
    let rail = MessageRailModel()
    /// 正在跳向某一句的那一程(排出目标、走、停准)
    var jumpTask: Task<Void, Never>?
    /// 列表此刻在不在底
    var atEnd = true
    /// 已经排了一次「换个起点」(见 adjustHistory),没做之前不重复排
    var historyPending = false
    /// 已经排了一个「等系统更新完再补一次」,没触发之前不重复排
    var settleCheckPending = false
    /// 那一次补要走一段(见 correctWhenSettled)
    var walkWanted = false
}
