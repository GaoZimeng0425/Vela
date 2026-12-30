import AppKit
import StatusSurface
import SwiftUI
import Testing
import TestWaits
@testable import Session
@testable import Vela

/// 滚动动画换上假节拍,一拍一拍地看:气泡进场、收场之后的状态、惯性余拍(真窗口)
@MainActor
@Suite("对话窗口滚动动画逐拍", .serialized, .windowTurn, .motionSwitch, .timeLimit(.minutes(5)))
struct ChatWindowGlideTests {
    @Test("气泡进场:途中比终态小,进度一拍拍往上,走完交还、节拍停掉")
    func bubbleGrowsIn() async throws {
        try await gliding { probe, glide, clock in
            clock.step(1)
            let early = try await bubble(probe), first = glide.entrance.progress
            clock.step(5)
            let midway = try await bubble(probe), second = glide.entrance.progress
            #expect(glide.entrance.messageID != nil && first < second && second < 1, "\(first) \(second)")
            clock.finish()
            let final = try await bubble(probe)
            #expect(early.width < final.width * 0.95 && early.width < midway.width && midway.width < final.width,
                    "\(early) \(midway) \(final)")
            #expect(glide.entrance.messageID == nil && glide.entrance.progress == 1)
            #expect(clock.isStopped)
        }
    }

    @Test("动画中途被取消:气泡直接到位,节拍停掉")
    func cancelFinishesTheEntrance() async throws {
        try await gliding { _, glide, clock in
            clock.step(3)
            #expect(glide.entrance.messageID != nil && glide.entrance.progress < 1)
            glide.cancel()
            #expect(glide.entrance.messageID == nil && glide.entrance.progress == 1)
            #expect(clock.isStopped)
        }
    }

    @Test("惯性把偏移带走了:认出是余拍的接着走到底;没认出来的停下并给「回到最新」——不停在中间", arguments: [true, false])
    func momentumNeverStrandsTheList(recognised: Bool) async throws {
        try await gliding { probe, glide, clock in
            clock.step(4)
            if recognised {
                #expect(glide.wheel(WheelInput(momentum: .changed, deltaY: 30)) == .swallow)
            }
            let list = try #require(probe.list)
            list.contentView.scroll(to: NSPoint(x: 0, y: list.contentView.bounds.minY - 60))
            list.reflectScrolledClipView(list.contentView)
            clock.finish()
            if recognised {
                await probe.settles { abs(ScrollTrack(list).remaining) < 2 }
                #expect(probe.item("回到最新") == nil)
            } else {
                await probe.settles { probe.item("回到最新") != nil }
            }
        }
    }

    @Test("新拨的一下滚轮、列表没挪:停下,手离开之后补到底")
    func wheelTouchCatchesUp() async throws {
        try await gliding { probe, glide, clock in
            clock.step(4)
            #expect(glide.wheel(WheelInput(deltaY: 3)) == .takeOver)
            #expect(clock.isStopped)
            let list = try #require(probe.list)
            await probe.settles { !clock.isStopped } // 手离开之后接着走一段
            clock.finish()
            await probe.settles { abs(ScrollTrack(list).remaining) < 2 }
        }
    }

    @Test("滚轮归不归消息列表:列表上算,输入框上不算")
    func wheelTargetsTheList() async throws {
        try await ChatWindowApprovalProbe.run(feed: ChatWindowFixture.conversation(rounds: 12)) { probe in
            await probe.settles { probe.list != nil && probe.inputView != nil }
            let list = try #require(probe.list), input = try #require(probe.inputView)
            let onList = list.convert(NSPoint(x: list.bounds.midX, y: list.bounds.midY), to: nil)
            let onInput = input.convert(NSPoint(x: input.bounds.midX, y: input.bounds.midY), to: nil)
            #expect(WheelInput.reaches(list, at: onList))
            #expect(!WheelInput.reaches(list, at: onInput))
        }
    }

    @Test("动画中途临时行换成真的那一行:进场接着走、不重放,列表不往回跳")
    func swappingTheRowMidGlide() async throws {
        var row = 0
        try await gliding(sending: { row = $0.feed.addPreparingInput(text: "新的一句", source: .text, attachments: [], mark: .pending) },
                          then: { probe, script, glide, clock in
                              clock.step(4)
                              let progress = glide.entrance.progress
                              #expect(glide.entrance.messageID == row)
                              let track = ScrollTrack(try #require(probe.list))
                              try script.say("新的一句")
                              script.feed.removeLocalRow(row)
                              await probe.settles { glide.entrance.messageID != row }
                              let swapped = try #require(glide.entrance.messageID, "进场还在走")
                              #expect(swapped > 0 && glide.entrance.progress == progress, "\(swapped) \(glide.entrance.progress)")
                              try await Task.sleep(for: .milliseconds(200))
                              clock.finish()
                              await probe.settles { abs(track.remaining) < 2 }
                              #expect(zip(track.offsets, track.offsets.dropFirst()).allSatisfy { $1 >= $0 - 0.5 }, "\(track.offsets)")
                          })
    }

    @Test("监听到的滚轮事件:列表上的惯性余拍吞掉;别处的、别的窗口的、新拨的一下都放行")
    func monitorSwallowsMomentum() async throws {
        try await gliding { probe, glide, clock in
            clock.step(4)
            let list = try #require(probe.list), input = try #require(probe.inputView)
            let onList = list.convert(NSPoint(x: list.bounds.midX, y: list.bounds.midY), to: nil)
            let onInput = input.convert(NSPoint(x: input.bounds.midX, y: input.bounds.midY), to: nil)
            @MainActor func swallows(_ window: NSWindow?, _ point: NSPoint, momentum: NSEvent.Phase = .changed) -> Bool {
                glide.swallows(window: window, at: point, phase: [], momentum: momentum, delta: CGSize(width: 0, height: 30))
            }
            #expect(swallows(probe.window, onList))
            #expect(!swallows(probe.window, onInput))
            #expect(!swallows(nil, onList))
            #expect(!clock.isStopped)
            #expect(!swallows(probe.window, onList, momentum: []), "新拨的一下:放行给列表")
            #expect(clock.isStopped)
        }
    }

    // MARK: - 道具

    /// 长对话里发出一句,节拍换成假的,停在动画刚开始
    private func gliding(_ body: (ChatWindowApprovalProbe, ScrollGlide, ManualClock) async throws -> Void) async throws {
        try await gliding(sending: { try $0.say("新的一句") }, then: { probe, _, glide, clock in try await body(probe, glide, clock) })
    }

    private func gliding(sending send: (MotionScript) throws -> Void,
                         then body: (ChatWindowApprovalProbe, MotionScript, ScrollGlide, ManualClock) async throws -> Void) async throws {
        try await ChatMotion.run(reduced: false) {
            let script = try MotionScript(rounds: 12)
            try await ChatWindowApprovalProbe.run(feed: script.feed) { probe in
                _ = try await ChatMotion.opened(probe)
                let glide = try #require(anchor(in: probe.window.contentView)?.glide)
                let clock = ManualClock()
                glide.makeClock = { clock }
                try send(script)
                await probe.settles { !clock.isStopped }
                try await body(probe, script, glide, clock)
            }
        }
    }

    private func anchor(in view: NSView?) -> ScrollGlideAnchorView? {
        guard let view else { return nil }
        return (view as? ScrollGlideAnchorView) ?? view.subviews.lazy.compactMap { anchor(in: $0) }.first
    }

    /// 刚发出那句话此刻在窗口里的样子
    private func bubble(_ probe: ChatWindowApprovalProbe) async throws -> CGRect {
        try await Task.sleep(for: .milliseconds(100))
        probe.refresh()
        return try #require(probe.frame(containing: "新的一句"))
    }
}

/// 假节拍:测试叫一下走一拍(一拍六十分之一秒)
@MainActor
final class ManualClock: GlideClock {
    private var tick: (@MainActor (TimeInterval) -> Void)?
    private var time: TimeInterval = 0
    var isStopped: Bool { tick == nil }

    func start(on view: NSView, tick: @escaping @MainActor (TimeInterval) -> Void) { self.tick = tick }

    func stop() { tick = nil }

    func step(_ count: Int) {
        for _ in 0..<count {
            time += 1.0 / 60
            tick?(time)
        }
    }

    /// 走到停(最多一秒的拍数)
    func finish() { step(60) }
}
