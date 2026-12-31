import CoreGraphics
import Session
import SwiftUI

/// 对话窗口的消息列表往哪儿滚(docs/design/chat-window.md「消息列表」「动效」)。纯逻辑,不碰视图:列表几何的一拍拍变化
/// 从 `geometryChanged` 进来,交回这一拍该做什么,视图照做。滚动位置从外面读不到、手势在测试进程里驱动不了,
/// 所以认人的规则全放在这里,拿探针实测过的几何序列当单测(ChatScrollFollowTests):
/// - **发出的话贴到可视范围的顶部**:列表里刚多出一句人说的,就记下它;它那一轮底下留出可视范围剩下的高,
///   它就贴在顶上,像对话的第一句那样。回复从它下面写起,没写满一屏时列表不动,写满了跟着底走
/// - **该在的位置要保持住**:停在最末的列表,内容或可视范围一变就回到最末(回复在写、过程折叠、输入卡片长高变矮、
///   窗口大小变了)。用户往上翻了就不追——免得每来一个字都被拽回去;翻回底部再追,发出下一句时也重新追。
///   只有用户自己的动作让他重新跟:翻回底部、发出一句、收起自己点开的过程。内容自己变短把列表带到最末
///   (后台那一轮跑完、过程自动收起)不算——他正在看的那几行没动,下一段回复一来就会把他顶走
/// - **停在上面时给一条回去的路**(`offersLatest`,「回到最新」那一粒):不在跟底、离底又超过 `latestGap`。
///   点它等于自己翻回了底部
struct ChatScrollFollow {
    /// 一拍几何变化之后该做什么
    enum Action: Equatable {
        /// 什么都不做
        case none
        /// 手指搭着没怎么动、回复却写长了:回到最末
        case catchUp
        /// 该跟而没到底:回到最末。可视范围刚变了的话系统还会自己更新几拍,过一会儿要再看一眼(`againLater`)
        case realign(againLater: Bool)
        /// 用户在挪列表:不补
        case userMoved
        /// 点开的一处正在收,内容一路在缩:这时候补会把点的那一处顶走,等它收完再看还差不差
        case afterFold
    }

    /// 判「到底」的容差:滚到底会差半个点到一个点
    static let atEndTolerance: CGFloat = 2
    /// 用户往上翻出多少才算离开底部:大约一行字。不到这个数就松手,列表仍回到最末——手指搭在触控板上带出来的一两点不算翻
    static let leaveSlack: CGFloat = 20
    /// 用户停下多久算这一回收尾。手指离开到惯性走完一般不到这个数;停了一会儿又挪,另起一回
    static let idleAfter: Duration = .milliseconds(400)
    /// 可视范围变了之后这么久之内,偏移自己动是系统在收尾(实测窗口大小变化分三四拍才更新完),不算用户。
    /// 这一会儿里用户的第一拍挪动记不上账:它算进了系统的收尾,最多让这一回晚一拍才开始
    static let settlingAfter: Duration = .milliseconds(200)

    /// 不在跟底时离底超过这么多,才给「回到最新」(与手机端同一个数)
    static let latestGap: CGFloat = 56

    /// 最新发出的一句(人说的)的号:列表把它贴在顶上的那一句。nil = 没有这样的一句(窗口刚打开、切回旧对话时看到的
    /// 历史,重新开始之后),列表只是跟底。它只管排版——它那一轮是列表的最后一块时,底下留出可视范围剩下的高
    /// (ChatView.room(underSentTurn:in:));滚到哪儿只看 `follows`
    private(set) var sentID: Int?
    /// 最近一次内容变化对发出的话意味着什么
    enum SentChange: Equatable {
        case none
        /// 新发出了一句:走一段动画
        case sent(Int)
        /// 同一句换了行号(临时行换成真的那一行):不是新发的
        case renamed(Int, Int)
    }

    private(set) var sentChange = SentChange.none
    /// 刚撤下去的、发出的那句的临时行(启动期「待发送」撤下后,真的那一行过一会儿才到)
    private var withdrawn: ChatFeed.Kind?
    /// 列表是不是该停在最末(该在的位置)
    private(set) var follows = true
    /// 用户点开、还没收起的过程(一轮的过程、一个工具组、一张任务卡、一步),按传入的记号记
    private var openedHistory: Set<String> = []
    /// 有没有哪一处是在列表停在最末的时候点开的:有的话,全收起来之后接着追。之后用户自己往上翻走了就不追了
    private var followsWhenHistoryOpened = false

    /// 上一拍几何里离最末还有多远
    private var distance: CGFloat = 0
    /// 动画正在把列表带向最末(ScrollGlide):这期间的几拍是它自己走的,不认人;用户接手由 glideInterrupted 进来
    private(set) var isGliding = false
    /// 动画刚走完,到这个时刻之前往下的挪动是它最后几拍迟到的结果
    private var glideSettlingUntil: ContinuousClock.Instant?

    /// 该不该给「回到最新」。跟着底的时候不给:内容瞬间长高、还没滚到的那一拍不能闪出来
    var offersLatest: Bool { !follows && distance > Self.latestGap }

    /// 收起的动画走到什么时候(没有在收为 nil)
    private var foldingUntil: ContinuousClock.Instant?

    /// 用户这一回还没收尾(手指还在动,或者刚停下来、还没有后来的变化替它收尾)
    var isScrolling: Bool { gesture != nil }
    /// 一回滚动的开头:那时列表追不追、偏移在哪
    private var gesture: Gesture?
    /// 刚让列表滚过一下、它的结果还没到:下一拍是它自己滚过去的结果,不当成用户挪的
    private var scrollRequested = false
    /// 列表最近一次被用户挪动的时刻、可视范围最近一次变大变小的时刻(没有过为 nil)
    private var movedAt: ContinuousClock.Instant?
    private var viewportChangedAt: ContinuousClock.Instant?

    /// 可视范围上面多了、少了一截,列表跟着挪了这么多,结果还没到
    private var shift: CGFloat = 0

    private struct Gesture {
        var following: Bool
        var offset: CGFloat
    }

    // MARK: - 哪句算发出的话

    /// 列表的内容变了。列表比原来多出一行、多的正是一句人说的 → 记下它、重新追:手上没结完的那一回滚动作废,
    /// 它是冲着上一段内容翻的。整场对话换掉了(切回旧对话、重新开始)→ 上一场里贴顶的那句、翻离底部,都不算数了,
    /// 照窗口刚打开那样停在最末。一回填进来好几行不算发出的话,也不贴顶。
    /// 交回「换了一场对话」:行号每场从头排,视图里按号记的别的东西(哪几轮点开着)也得跟着清
    @discardableResult
    mutating func messagesChanged(from old: [ChatFeed.Message], to new: [ChatFeed.Message]) -> Bool {
        sentChange = .none
        // 发出的那句是临时行的话,它要撤下去了
        let temporary = old.first { $0.id == sentID && $0.id < 0 }.flatMap { row in
            new.contains { $0.id == row.id } ? nil : row
        }
        if let temporary, let real = replacement(of: temporary, in: new, from: old) {
            sentID = real
            sentChange = .renamed(temporary.id, real)
            return false
        }
        if new.count == old.count + 1, let sent = new.last(where: \.isSpokenByUser), isAppended(sent, after: old, in: new) {
            let isReturning = withdrawn == sent.kind
            withdrawn = nil
            sentID = sent.id
            sentChange = isReturning ? .none : .sent(sent.id)
            follows = true
            dropGesture()
        } else if isAnotherConversation(old, now: new) {
            sentID = nil
            // 整张列表只有那一行临时的话时,撤下它看着像换了一场对话
            withdrawn = new.isEmpty ? temporary.flatMap(Self.returning) : nil
            follows = true
            openedHistory = []
            followsWhenHistoryOpened = false
            dropGesture()
            return true
        }
        if let kind = temporary.flatMap(Self.returning) { withdrawn = kind }
        // 记着的那句被撤走了(还没轮到的一句可以撤):号留着也不会再有哪一块对得上,顺手忘掉
        if let sentID, !new.contains(where: { $0.id == sentID }) { self.sentID = nil }
        return false
    }

    /// 撤下之后真的那一行还会来的,只有启动期「待发送」的那种;别的撤下(发送被拒)不记,原样重发是新发的一句
    private static func returning(_ temporary: ChatFeed.Message) -> ChatFeed.Kind? {
        temporary.mark == .unsent ? temporary.kind : nil
    }

    /// `temporary` 撤下的同一拍里,列表多了一行内容一样的、别的行一行没动:交回它的号
    private func replacement(of temporary: ChatFeed.Message, in new: [ChatFeed.Message], from old: [ChatFeed.Message]) -> Int? {
        let known = Set(old.map(\.id))
        let added = new.filter { !known.contains($0.id) }
        guard added.count == 1, let real = added.first, real.kind == temporary.kind,
              new.filter({ $0.id != real.id }).map(\.id) == old.filter({ $0.id != temporary.id }).map(\.id) else { return nil }
        return real.id
    }

    /// 是不是换了一场对话:原来列表上的行,一行都没原样留下来(清空了,或者每一行的号、内容都对不上)。
    /// 行号在每场对话里从头排,所以光认号不行,得连内容一起认;正在跑的工具调用、流式草稿的内容会变,
    /// 但同一场对话里别的行还在
    private func isAnotherConversation(_ old: [ChatFeed.Message], now new: [ChatFeed.Message]) -> Bool {
        guard !old.isEmpty else { return false }
        var current: [Int: ChatFeed.Kind] = [:]
        for message in new { current[message.id] = message.kind }
        return !old.contains { current[$0.id] == $0.kind }
    }

    /// 窗口重新出现:回到最末
    mutating func reappeared() {
        follows = true
        openedHistory = []
        followsWhenHistoryOpened = false
        dropGesture()
    }

    /// 用户点了「回到最新」:等于自己翻回了底部。手上那一回滚动作废;点开着的过程不动
    mutating func latestRequested() {
        follows = true
        dropGesture()
    }

    /// 用户点了指示条上的一条:跳过去是在看历史,停止跟底;点开的过程收起来也不把他拽回最末
    mutating func jumpRequested() {
        follows = false
        followsWhenHistoryOpened = false
        dropGesture()
    }

    // MARK: - 动画走着

    mutating func glideBegan() {
        isGliding = true
        scrollRequested = false
    }

    /// 走完了(或作废了):交回瞬时跟底
    mutating func glideEnded(now: ContinuousClock.Instant) {
        guard isGliding else { return }
        isGliding = false
        glideSettlingUntil = now + Self.settlingAfter
    }

    /// 动画走着时用户接手,把列表从 `from` 挪到了 `to`:从这一刻起照他自己翻的算
    mutating func glideInterrupted(from: CGFloat, to: CGFloat, distanceToEnd: CGFloat, now: ContinuousClock.Instant) {
        isGliding = false
        distance = distanceToEnd
        scrollBegan(at: from)
        scrolled(to: to, distanceToEnd: distanceToEnd)
        movedAt = now
    }

    /// 用户点开一轮的过程、一个工具组、一张任务卡(`key` 是调用方给这一处的记号):是在看历史。列表停住不追,
    /// 展开出来的内容才出现在组头的下面。只要有一处是在列表停在最末的时候点开的,全收起来之后接着追(historyClosed)
    mutating func historyOpened(_ key: String) {
        followsWhenHistoryOpened = follows || followsWhenHistoryOpened
        openedHistory.insert(key)
        follows = false
        dropGesture()
    }

    /// 用户收起了点开的一处。全收起来、而且点开之前是停在最末的,接着追——收起之后内容缩短,离最末还差一截
    /// (看的过程里回复来了)也回到最末。点开之后往上翻走了的不追。它里面点开着的(记号是它的后面加「/」)跟着看不见了,一起算收起。`foldingUntil`:收起的动画走到什么时候,走完之前不补
    mutating func historyClosed(_ key: String, foldingUntil end: ContinuousClock.Instant? = nil) {
        openedHistory = openedHistory.filter { $0 != key && !$0.hasPrefix(key + "/") }
        foldingUntil = end
        if openedHistory.isEmpty, followsWhenHistoryOpened {
            follows = true
            followsWhenHistoryOpened = false
            dropGesture()
        }
    }

    /// 多出来的那一行正是 `sent`:去掉它,剩下的行与原来一行不差、次序不变(插在草稿前面的插话也算)。
    /// 行的标记会变(「待处理」去掉),所以只比号和内容。内容只比到那一句之前的行——它后面只可能是流式草稿,文字随时在长;
    /// 工具调用那一行不比内容:它落定的时候同一行的内容会变,可能正好和这句上屏落在同一拍
    private func isAppended(_ sent: ChatFeed.Message, after old: [ChatFeed.Message], in new: [ChatFeed.Message]) -> Bool {
        var kept = new
        guard let index = kept.firstIndex(where: { $0.id == sent.id }) else { return false }
        kept.remove(at: index)
        return zip(kept, old).allSatisfy { $0.id == $1.id }
            && zip(kept.prefix(index), old.prefix(index)).allSatisfy { $0.isToolCall || $0.kind == $1.kind }
    }

    // MARK: - 一拍几何变化

    /// 视图让列表滚了一下(回到最末):下一拍是它自己滚过去的结果,不当成用户挪的
    mutating func noteScrollRequested() {
        scrollRequested = true
    }

    /// 可视范围上面接上了更早的内容(`delta` 为正)或收走了一截,列表跟着挪了同样多:看着的没动,不算用户挪的。
    /// 手上这一回的起点一起挪,不然一口气从底部翻上来的人会被认成没离开过底部
    mutating func contentShifted(by delta: CGFloat) {
        gesture?.offset += delta
        shift += delta
    }

    /// 用户的手正搭在列表上(这一会儿挪过):这时候列表别自己滚。回复一个字一个字来的时候慢慢往上拖,
    /// 每来一个字都被拽回底部,永远拖不出「一行字」;手在就让它去,离开一行字之外照旧算翻走了。
    /// 手停下来之后由 geometryChanged 收尾:没怎么动的,那时再补一下
    func handIsOn(now: ContinuousClock.Instant) -> Bool {
        isScrolling && !isIdle(now)
    }

    /// 列表的几何变了一拍(`old` 是上一拍,`new` 是这一拍)。先认是谁动的:
    /// - **用户在滚**:偏移变了,又不是我们让滚的那一下,也不是系统自己在挪。只在他这一拍上记追不追,不补
    /// - **用户的手还在**(一会儿之内挪过):不补;停了一会儿就把这一回收尾,手指没怎么动而回复写长了就交回补一下
    /// - **没人动,内容长高缩短**(回复在写、过程折叠)、**可视范围变了**(窗口大小、输入卡片高低):该跟而没到底就回到最末
    ///
    /// 系统自己在挪的时刻:窗口刚建好、几何还没量过;可视范围刚变了(`settlingAfter` 之内);内容变短之后列表有一瞬
    /// 越过了底,被拉回来。偏移变了、内容变没变不管——按需排版的列表一滚,没排出来的块估值跟着变,内容的高度也会变
    mutating func geometryChanged(from old: ScrollGeometry, to new: ScrollGeometry, now: ContinuousClock.Instant) -> Action {
        var old = old
        if shift != 0, new.contentOffset.y != old.contentOffset.y {
            old.contentOffset.y += shift
            old.contentSize.height += shift
            shift = 0
        }
        // 我们让滚的那一下总是朝着最末去(偏移变大);结果没来之前用户往上翻的那一拍不能被它遮住
        let requested = scrollRequested && new.contentOffset.y > old.contentOffset.y
        if requested { scrollRequested = false }
        let viewportChanged = old.containerSize != new.containerSize || old.contentInsets != new.contentInsets
        if viewportChanged { viewportChangedAt = now }
        if new.containerSize.height > 0 { distance = Self.distanceToEnd(new) } // 还没量过的那一拍不记

        if isGliding { return .none }

        let moved = new.contentOffset.y != old.contentOffset.y
        let glideTail = new.contentOffset.y > old.contentOffset.y && glideSettlingUntil.map { now < $0 } ?? false
        let idle = isIdle(now)
        let systemSettling = old.containerSize.height == 0 || Self.distanceToEnd(old) < -Self.atEndTolerance
            || viewportChangedAt.map { now - $0 < Self.settlingAfter } ?? false
        if moved, !requested, systemSettling, Self.atBottom(new), isScrolling {
            // 回弹、被拉回底部:这一回的起点挪到这儿,免得回弹之后轻拨一下被算成翻远了
            scrolled(to: new.contentOffset.y, distanceToEnd: Self.distanceToEnd(new))
        }
        if moved, !requested, !systemSettling, !glideTail {
            if idle { // 上一回收尾,另起一回
                scrollEnded(at: old.contentOffset.y, atBottom: Self.atBottom(old))
                scrollBegan(at: old.contentOffset.y)
            }
            scrolled(to: new.contentOffset.y, distanceToEnd: Self.distanceToEnd(new))
            movedAt = now
            // 点开着历史的时候,用户自己的手往上翻出了一行字:收起之后不追。看他挪了多远,不看离最末多远——
            // 看的过程里回复来了,列表本来就已经离最末很远,那不是他翻的
            if !follows, let gesture, new.contentOffset.y - gesture.offset < -Self.leaveSlack { followsWhenHistoryOpened = false }
            return .userMoved
        }
        var catchUp = false
        if isScrolling {
            guard idle else { return .none }
            // 用户挪过地方:这一拍照常按内容、可视范围的变化往下补
            catchUp = scrollEnded(at: new.contentOffset.y, atBottom: Self.atBottom(new))
        }
        if catchUp { return .catchUp }
        guard follows, !Self.atBottom(new) else { return .none }
        if isFolding(now: now) { return .afterFold }
        return old.contentSize != new.contentSize || viewportChanged ? .realign(againLater: viewportChanged) : .none
    }

    /// 点开的一处还在收
    func isFolding(now: ContinuousClock.Instant) -> Bool {
        foldingUntil.map { now < $0 } ?? false
    }

    // MARK: - 用户的手

    private func isIdle(_ now: ContinuousClock.Instant) -> Bool {
        movedAt.map { now - $0 > Self.idleAfter } ?? true
    }

    /// 手上这一回作废:换了一段内容(发出一句、换了对话、点开历史),它是冲着上一段内容翻的
    private mutating func dropGesture() {
        gesture = nil
        movedAt = nil
    }

    /// 用户开始滚列表
    private mutating func scrollBegan(at offset: CGFloat) {
        gesture = Gesture(following: follows, offset: offset)
    }

    /// 用户滚了一拍:列表现在偏移在 `offset`,离最末还有 `distanceToEnd`。
    /// 在底部就追,并且从这一刻起按「从追开始的」算——收尾时再看「在不在底」就晚了:手指搭着的那一会儿回复可能又写长了。
    /// 不在底部,这一回是从「追」开始的:只看他自己的手,往上翻出 `leaveSlack` 之外才算离开底部。不能拿「离最末多远」来判,
    /// 手指搭着的时候回复还在写,内容自己会长出底部。这一回是从「不追」开始的:还没回到底部,照旧不追。
    /// 没有开着的回合就不动:内容变短之后系统把列表拉回最末,不是用户翻回了底部
    private mutating func scrolled(to offset: CGFloat, distanceToEnd: CGFloat) {
        guard let gesture else { return }
        if distanceToEnd <= Self.atEndTolerance {
            follows = true
            self.gesture = Gesture(following: true, offset: offset)
        } else {
            follows = gesture.following && offset - gesture.offset >= -Self.leaveSlack
        }
    }

    /// 用户停下了(手指离开、惯性走完),停在 `offset`:这一回结束,按他自己的手定追不追。
    /// 交回「手指没怎么动、列表却该追」:这一会儿内容自己长了出来,调用的一方要补一下。
    /// 没有开始那一拍的「停下」只恢复、不关:几何还没量准的那一拍报的停下,不能把追关掉。
    /// 另起一回之前替上一回收尾时,交回的那一下不看(新的手势接着就开始了)
    @discardableResult
    private mutating func scrollEnded(at offset: CGFloat, atBottom: Bool) -> Bool {
        guard let gesture else {
            if atBottom { follows = true }
            return false
        }
        follows = gesture.following && (atBottom || offset - gesture.offset >= -Self.leaveSlack)
        let barelyMoved = abs(offset - gesture.offset) <= Self.leaveSlack
        self.gesture = nil
        return follows && barelyMoved
    }

    // MARK: - 在不在底

    /// 内容的末尾(连底部那道空)离可视范围的底还有多远:到底为 0,回弹过头是负数。
    /// 只用偏移、内衬、可视范围的高来算,不用 `visibleRect`:真实运行时它连上下内衬一起算,手工构造的几何(单测)里它不连
    static func distanceToEnd(_ geometry: ScrollGeometry) -> CGFloat {
        geometry.contentSize.height - (geometry.contentOffset.y + geometry.contentInsets.top + geometry.containerSize.height)
    }

    /// 列表是不是到了底
    static func atBottom(_ geometry: ScrollGeometry) -> Bool {
        distanceToEnd(geometry) <= atEndTolerance
    }
}

private extension ChatFeed.Message {
    /// 工具调用那一行
    var isToolCall: Bool {
        if case .tool = kind { return true }
        return false
    }

    /// 人说的(打字、语音);事件来源标签不算
    var isSpokenByUser: Bool {
        if case .user(_, let source) = kind { return source.isPerson }
        return false
    }
}
