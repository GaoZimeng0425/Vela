import AgentCore
import AppKit
import SessionCore
import StatusSurface
import Testing
@testable import Session
@testable import Vela

/// 指示条那条竖带上的滚轮,和跳的途中用户接手(docs/design/chat-window.md「消息指示条」「动效」)
@MainActor
@Suite("对话窗口指示条滚轮与接手", .serialized, .windowTurn, .motionSwitch, .timeLimit(.minutes(3)))
struct ChatWindowRailWheelTests {
    /// 收得到滚轮的假列表
    private final class Spy: NSView {
        var wheels = 0
        override func scrollWheel(with _: NSEvent) { wheels += 1 }
    }

    private func find<View: NSView>(_ type: View.Type, in view: NSView?) -> View? {
        guard let view else { return nil }
        return (view as? View) ?? view.subviews.lazy.compactMap { find(type, in: $0) }.first
    }

    /// 某一条指示线正中,窗口坐标
    private func point(onTick round: Int, _ probe: ChatWindowApprovalProbe) throws -> NSPoint {
        let item = try #require(probe.items.first { $0.text.hasPrefix("跳到:第 \(round) 句") })
        let height = try #require(probe.window.contentView?.superview).bounds.height
        return NSPoint(x: item.frame.midX, y: height - item.frame.midY)
    }

    /// 当作正在派发一个滚轮事件
    private func scrolling(_ body: () throws -> Void) rethrows {
        let real = RailWheelView.isDispatchingWheel
        defer { RailWheelView.isDispatchingWheel = real }
        RailWheelView.isDispatchingWheel = { true }
        try body()
    }

    private func opened(_ probe: ChatWindowApprovalProbe) async throws -> NSScrollView {
        await probe.settles {
            (probe.list?.contentView.bounds.minY ?? 0) > 200 && probe.items.contains { $0.text.hasPrefix("跳到:") }
        }
        try await Task.sleep(for: .milliseconds(500))
        return try #require(probe.list)
    }

    private func remaining(_ list: NSScrollView) -> CGFloat {
        (list.documentView?.frame.height ?? 0) + list.contentInsets.bottom - list.contentView.bounds.maxY
    }

    @Test("竖带上的滚轮交给消息列表;别的事件照旧归指示条")
    func wheelReachesTheList() async throws {
        try await ChatMotion.run(reduced: true) {
            try await ChatWindowApprovalProbe.run(feed: ChatWindowFixture.conversation(rounds: 12)) { probe in
                let list = try await opened(probe)
                let root = try #require(probe.window.contentView?.superview)
                let tick = try point(onTick: 5, probe)
                #expect(!(root.hitTest(tick) is RailWheelView), "不是滚轮事件时不接")
                let source = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                                                  wheel1: 30, wheel2: 0, wheel3: 0))
                let event = try #require(NSEvent(cgEvent: source))
                try scrolling {
                    let hit = try #require(root.hitTest(tick) as? RailWheelView)
                    #expect(hit.target() === list)
                    #expect(WheelInput.reaches(list, at: tick))
                    let spy = Spy()
                    hit.target = { spy }
                    hit.scrollWheel(with: event)
                    #expect(spy.wheels == 1)
                }
            }
        }
    }

    @Test("跳的途中在竖带上拨滚轮算接手")
    func wheelOnTheRailTakesOverAJump() async throws {
        try await jumping { probe, glide, clock, _ in
            let tick = try point(onTick: 3, probe)
            scrolling {
                _ = glide.swallows(window: probe.window, at: tick, phase: .began, momentum: [], delta: CGSize(width: 0, height: -10))
            }
            #expect(clock.isStopped)
        }
    }

    @Test("跳的途中往哪个方向拨都算接手;接手之后不再往目标走,翻回底部照旧跟着走")
    func takingOverEndsTheJump() async throws {
        try await jumping { probe, glide, clock, script in
            let list = try #require(probe.list)
            clock.step(3)
            #expect(glide.wheel(WheelInput(phase: .began, deltaY: -10)) == .takeOver)
            #expect(clock.isStopped)
            let stopped = list.contentView.bounds.minY
            try await Task.sleep(for: .milliseconds(500))
            // 机器忙时行还在排,系统按新行高把偏移挪几点,不算还在走;真往目标(第 1 句)去是几千点
            let now = list.contentView.bounds.minY
            #expect(clock.isStopped)
            #expect(abs(now - stopped) < list.contentView.bounds.height / 2, "\(stopped) → \(now)")
            probe.scroll(list, to: .maxY)
            try await Task.sleep(for: .milliseconds(400))
            let height = try #require(list.documentView).frame.height
            try script.reply(String(repeating: "又来了一段很长的回复,要占好几行。", count: 20))
            // 先等回复排出来:不然没长高时本来就在底
            await probe.settles { (list.documentView?.frame.height ?? 0) > height + 100 }
            await probe.settles { abs(remaining(list)) < 2 }
        }
    }

    @Test("跳的途中系统把偏移往回挪了一点:不算用户接手,接着走到")
    func systemNudgeDoesNotStopTheJump() async throws {
        try await jumping { probe, _, clock, _ in
            let list = try #require(probe.list)
            clock.step(3)
            ScrollGlide.place(list, at: list.contentView.bounds.minY - 30)
            clock.step(1)
            #expect(!clock.isStopped)
            clock.finish()
            #expect(clock.isStopped)
        }
    }

    @Test("刚点下、还没起步就发出一句:那一程作废,走到最末")
    func sendingBeforeTheJumpStarts() async throws {
        try await ChatMotion.run(reduced: false) {
            let script = try MotionScript(rounds: 30)
            try await ChatWindowApprovalProbe.run(feed: script.feed) { probe in
                let list = try await opened(probe)
                let glide = try #require(find(ScrollGlideAnchorView.self, in: probe.window.contentView)?.glide)
                let clock = ManualClock()
                glide.makeClock = { clock }
                // 点、发、排版中间不让出主线程:发出的那句赶在跳的那一程起步之前到
                probe.click(try #require(probe.items.first { $0.text.hasPrefix("跳到:第 1 句") }))
                try script.say("新的一句")
                probe.refresh()
                try await Task.sleep(for: .milliseconds(600))
                clock.finish()
                await probe.settles { abs(remaining(list)) < 2 }
                try await Task.sleep(for: .milliseconds(400))
                #expect(abs(remaining(list)) < 2, "\(remaining(list))")
            }
        }
    }

    @Test("换了一场对话:鼠标停着的那一条不留到下一场")
    func switchingDropsTheHover() async throws {
        try await ChatMotion.run(reduced: true) {
            let script = try MotionScript(rounds: 12)
            try await ChatWindowApprovalProbe.run(feed: script.feed) { probe in
                _ = try await opened(probe)
                let model = try #require(find(MessageRailAnchorView.self, in: probe.window.contentView)?.model)
                model.hovered = 2
                let store = SessionStore()
                let registry = SessionProjectionRegistry(store: store)
                let inbox = try registry.register(InboxProjection())
                let chat = try registry.register(ChatProjection())
                try script.feed.follow(store.create("other-\(UUID().uuidString.prefix(8))"), chat: chat, inbox: inbox, registry: registry)
                await probe.settles { model.hovered == nil }
            }
        }
    }

    /// 长对话里点第 1 条,节拍换成假的,停在动画刚开始
    private func jumping(_ body: (ChatWindowApprovalProbe, ScrollGlide, ManualClock, MotionScript) async throws -> Void) async throws {
        try await ChatMotion.run(reduced: false) {
            let script = try MotionScript(rounds: 30)
            try await ChatWindowApprovalProbe.run(feed: script.feed) { probe in
                _ = try await opened(probe)
                let glide = try #require(find(ScrollGlideAnchorView.self, in: probe.window.contentView)?.glide)
                let clock = ManualClock()
                glide.makeClock = { clock }
                probe.click(try #require(probe.items.first { $0.text.hasPrefix("跳到:第 1 句") }))
                await probe.settles { !clock.isStopped }
                try await body(probe, glide, clock, script)
            }
        }
    }
}
