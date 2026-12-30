import AgentCore
import AppKit
import SessionCore
import StatusSurface
import Testing
@testable import Session
@testable import Vela

/// 对话窗口里用户自己引起的滚动走动画(docs/design/chat-window.md「动效」),在真窗口里量:偏移每变一次记一拍
/// (监听滚动视图,不按时间采样,机器忙也漏不掉)。判定的纯逻辑在 ChatScrollFollowTests、ScrollGlideTests
@MainActor
@Suite("对话窗口滚动动画", .serialized, .windowTurn, .motionSwitch, .timeLimit(.minutes(5)))
struct ChatWindowMotionTests {
    private let title = "回到最新"

    private func motion(reduced: Bool, _ body: () async throws -> Void) async throws {
        let system = ReducedMotion.isOn
        defer { ReducedMotion.isOn = system }
        ReducedMotion.isOn = { reduced }
        try await body()
    }

    @Test("发出一句:偏移经过起终点之间的若干拍、只往前不回跳、正好停到底")
    func sendingGlides() async throws {
        try await motion(reduced: false) {
            let script = try MotionScript(rounds: 12)
            try await ChatWindowApprovalProbe.run(feed: script.feed) { probe in
                let track = try await opened(probe)
                try script.say("新的一句")
                await track.settles(probe)
                track.expectGlide()
            }
        }
    }

    @Test("动画走着时来了「进行中」与流式增量:照样单调走到新的底,不被一脚踢到终点")
    func deltasDoNotCutTheGlide() async throws {
        try await motion(reduced: false) {
            let script = try MotionScript(rounds: 12)
            try await ChatWindowApprovalProbe.run(feed: script.feed) { probe in
                let track = try await opened(probe)
                var deltas = 0
                // 走出第一拍就插:「进行中」那一行,接着两个增量
                track.onStep = { count in
                    guard count <= 3 else { return }
                    deltas += 1
                    Task { @MainActor in
                        if count == 1 { script.feed.turnBegan() } else { script.feed.handle(TextDelta("正在写第一段。\n\n")) }
                    }
                }
                try script.say("新的一句")
                await track.settles(probe)
                #expect(deltas >= 2, "确实插进了动画中间")
                track.expectGlide()
            }
        }
    }

    @Test("没在滚动画时,流式增量仍一拍到位")
    func deltaWhileFollowingIsInstant() async throws {
        try await motion(reduced: false) {
            let script = try MotionScript(rounds: 12)
            try await ChatWindowApprovalProbe.run(feed: script.feed) { probe in
                let track = try await opened(probe)
                script.feed.turnBegan()
                await track.settles(probe)
                track.restart()
                script.feed.handle(TextDelta("第一段。\n\n第二段。\n\n第三段。\n\n第四段。"))
                await track.settles(probe)
                #expect(track.between.count <= 1, "\(track.offsets)")
                #expect(abs(track.remaining) < 2)
            }
        }
    }

    @Test("点「回到最新」:从很上面先跳到离底一屏内,再走完最后一段,正好停到底")
    func latestGlidesTheLastStretch() async throws {
        try await motion(reduced: false) {
            let script = try MotionScript(rounds: 30)
            try await ChatWindowApprovalProbe.run(feed: script.feed) { probe in
                let track = try await opened(probe)
                let list = track.list
                probe.scroll(list, to: .minY)
                await probe.settles { probe.item(title) != nil }
                track.restart()
                try await probe.clickWhenReady(title)
                await track.settles(probe)
                #expect(abs(track.remaining) < 2, "\(track.offsets)")
                let end = try #require(track.offsets.last)
                let top = track.offsets[0]
                let walked = track.offsets.drop { $0 <= top + 1 } // 开头几拍还在原地(放手时挪的半个点)
                #expect(walked.allSatisfy { end - $0 <= list.frame.height + 2 }, "\(track.offsets)")
                #expect(walked.filter { end - $0 > 2 }.count >= 3, "\(track.offsets)")
                #expect(zip(walked, walked.dropFirst()).allSatisfy { $1 >= $0 - 0.5 }, "\(track.offsets)")
                await probe.settles { probe.item(title) == nil }
            }
        }
    }

    @Test("动画走着时用户往上翻:立刻停下、交还给他,不再拽回去,「回到最新」出来")
    func userTakesOver() async throws {
        try await motion(reduced: false) {
            let script = try MotionScript(rounds: 12)
            try await ChatWindowApprovalProbe.run(feed: script.feed) { probe in
                let track = try await opened(probe)
                let list = track.list
                var pulled: CGFloat?
                track.onStep = { count in
                    guard count == 4, pulled == nil else { return }
                    pulled = list.contentView.bounds.minY
                    Task { @MainActor in
                        // 同触控板、滚动条:先说一声「用户开始滚了」,再往上挪
                        NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: list)
                        let target = list.contentView.bounds.minY - 200
                        pulled = target
                        list.contentView.scroll(to: NSPoint(x: 0, y: target))
                        list.reflectScrolledClipView(list.contentView)
                    }
                }
                try script.say("新的一句")
                await track.settles(probe)
                let target = try #require(pulled)
                // 按需排版的估值变了时系统会跟着挪一点,但不能再往最末拽
                #expect(track.remaining > ChatScrollFollow.latestGap, "\(target) \(track.offsets)")
                await probe.settles { probe.item(title) != nil }
            }
        }
    }

    @Test("开了「减少动态效果」:发出一句、点「回到最新」都一拍到位")
    func reducedMotionJumps() async throws {
        try await motion(reduced: true) {
            let script = try MotionScript(rounds: 12)
            try await ChatWindowApprovalProbe.run(feed: script.feed) { probe in
                let track = try await opened(probe)
                try script.say("新的一句")
                await track.settles(probe)
                #expect(track.between.count <= 1, "\(track.offsets)")
                #expect(abs(track.remaining) < 2)
                probe.scroll(track.list, to: .minY)
                await probe.settles { probe.item(title) != nil }
                track.restart()
                try await probe.clickWhenReady(title)
                await track.settles(probe)
                #expect(track.between.count <= 1, "\(track.offsets)")
                #expect(abs(track.remaining) < 2)
            }
        }
    }

    /// 等窗口停在底再开始记(同 ChatWindowLatestTests.opened)
    private func opened(_ probe: ChatWindowApprovalProbe) async throws -> ScrollTrack {
        await probe.settles { (probe.list?.contentView.bounds.minY ?? 0) > 200 }
        try await Task.sleep(for: .milliseconds(500))
        return ScrollTrack(try #require(probe.list))
    }
}

/// 消息列表偏移的逐拍记录
@MainActor
final class ScrollTrack {
    let list: NSScrollView
    private(set) var offsets: [CGFloat] = []
    /// 每记下一拍叫一次,带着这是第几拍
    var onStep: ((Int) -> Void)?
    private var observer: NSObjectProtocol?

    init(_ list: NSScrollView) {
        self.list = list
        restart()
        list.contentView.postsBoundsChangedNotifications = true
        observer = NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: list.contentView,
                                                          queue: nil) { [weak self] _ in
            MainActor.assumeIsolated { self?.record() }
        }
    }

    isolated deinit {
        observer.map(NotificationCenter.default.removeObserver)
    }

    func restart() { offsets = [list.contentView.bounds.minY] }

    private func record() {
        let now = list.contentView.bounds.minY
        guard now != offsets.last else { return }
        offsets.append(now)
        onStep?(offsets.count - 1)
    }

    /// 离列表自己滚得到的最末还有多远
    var remaining: CGFloat {
        (list.documentView?.frame.height ?? 0) + list.contentInsets.bottom - list.contentView.bounds.maxY
    }

    /// 落在起点与终点之间的那些拍
    var between: [CGFloat] {
        guard let first = offsets.first, let last = offsets.last else { return [] }
        return offsets.filter { $0 > min(first, last) + 2 && $0 < max(first, last) - 2 }
    }

    /// 内容高与偏移连着 6 眼不变才算走完(每眼 50ms)
    func settles(_ probe: ChatWindowApprovalProbe, atLeast: Int = 2, sourceLocation: SourceLocation = #_sourceLocation) async {
        var looks: [[CGFloat]] = []
        await probe.settles(sourceLocation: sourceLocation) {
            looks.append([list.documentView?.frame.height ?? 0, list.contentView.bounds.minY])
            return looks.count >= 6 && Set(looks.suffix(6)).count == 1 && offsets.count >= atLeast
        }
    }

    /// 往下走了一段:经过起终点之间的若干拍、只往前不回跳、正好停到底
    func expectGlide(sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(between.count >= 3, "\(offsets)", sourceLocation: sourceLocation)
        #expect(zip(offsets, offsets.dropFirst()).allSatisfy { $1 >= $0 - 0.5 }, "\(offsets)", sourceLocation: sourceLocation)
        #expect(abs(remaining) < 2, "\(remaining) \(offsets)", sourceLocation: sourceLocation)
    }
}

/// 一场还能接着说话、回话的会话
@MainActor
final class MotionScript {
    let feed = ChatFeed()
    private let store = SessionStore()
    private let session: SessionLog

    init(rounds: Int) throws {
        let registry = SessionProjectionRegistry(store: store)
        let inbox = try registry.register(InboxProjection())
        let chat = try registry.register(ChatProjection())
        session = try store.create("motion-\(UUID().uuidString.prefix(8))")
        for index in 0..<rounds {
            try say("第 \(index) 句:整理一下周报")
            try reply("整理好了,一共三条:进度、风险、下周安排。第 \(index) 版放在桌面上。")
        }
        try feed.follow(session, chat: chat, inbox: inbox, registry: registry)
    }

    func say(_ text: String) throws {
        let id = "u\(session.seq.value)"
        let body = EventInputLabel.render(source: .text, title: id, body: PointingMessage.render(transcript: text, pointed: []))
        try session.append(.userMessage(UserMessage(id: id, content: [.text(TextBlock(text: body))], source: .user)), surfaceOp: .append)
    }

    func reply(_ text: String) throws {
        let message = SessionCore.AssistantMessage(id: "r\(session.seq.value)", content: [.text(TextBlock(text: text))],
                                                   source: ModelMessageSource(provider: "p", model: "m"))
        try session.append(.assistantMessage(AssistantMessageData(turn: 1, step: 1, message: message, stream: [])), surfaceOp: .append)
    }
}
