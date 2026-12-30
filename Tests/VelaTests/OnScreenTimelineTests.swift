import AppKit
import SwiftUI
import Testing
import TestTempRoot
import TestWaits
@testable import Session
@testable import Vela

/// 循环动画(在跑那一步的扫光、「进行中」的三个点)只在窗口看得见时走
@MainActor
@Suite("循环动画只在屏上走", .serialized, .windowTurn, .timeLimit(.minutes(3)))
struct OnScreenTimelineTests {
    /// 看不看得见由测试说了算的窗
    private final class StagedWindow: NSWindow {
        var isSeen = false {
            didSet { NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: self) }
        }

        override var occlusionState: NSWindow.OcclusionState { isSeen ? .visible : [] }
    }

    private final class Count { var value = 0 }

    /// 数自己排了几次版
    private final class CountingHost<Content: View>: NSHostingView<Content> {
        let layouts = Count()
        override func layout() {
            super.layout()
            layouts.value += 1
        }
    }

    private func stage(_ content: NSView, size: NSSize = NSSize(width: 200, height: 60)) -> StagedWindow {
        _ = NSApplication.shared
        let window = StagedWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = content
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.orderBack(nil)
        return window
    }

    private func beating(_ beats: Count) -> StagedWindow {
        func beat() -> Color {
            beats.value += 1
            return .clear
        }
        return stage(NSHostingView(rootView: OnScreenTimeline(interval: 0.02) { _ in beat() }))
    }

    /// 旁边那扇看得见的窗又走了 `beats` 拍:过了这么久
    private func pass(_ clock: Count, beats: Int = 20) async {
        let goal = clock.value + beats
        #expect(await TestWaits.untilOnMain(within: .seconds(20)) { clock.value >= goal })
    }

    @Test("看不见时一次都不重画,露出来接着走,再被盖住又停")
    func stopsOutOfSight() async throws {
        let (clock, beats) = (Count(), Count())
        let near = beating(clock), window = beating(beats)
        defer { [near, window].forEach { $0.close() } }
        near.isSeen = true
        await pass(clock)
        let unseen = beats.value
        await pass(clock)
        #expect(beats.value == unseen, "还没露过面就走了 \(beats.value - unseen) 拍")
        window.isSeen = true
        #expect(await TestWaits.untilOnMain(within: .seconds(20)) { beats.value > unseen + 10 })
        window.isSeen = false
        await pass(clock, beats: 5) // 正在路上的那一拍走完
        let covered = beats.value
        await pass(clock)
        #expect(beats.value == covered, "被盖住以后又走了 \(beats.value - covered) 拍")
    }

    @Test("整扇对话窗口:有一步在跑、有三个点,看不见时一次都不排版;看得见时在走")
    func chatWindowRestsOutOfSight() async throws {
        let clock = Count()
        let near = beating(clock)
        near.isSeen = true
        let feed = ChatFeed()
        feed.turnBegan()
        feed.messages = [ChatFeed.Message(id: 1, kind: .user("整理桌面", .text), mark: nil),
                         ChatFeed.Message(id: 2, kind: .tool(callID: "c1", name: "look", summary: "桌面", status: .running), mark: nil)]
        let suite = TestTempRoot.suiteName("onScreen")
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let pin = ChatPinModel(defaults: try #require(UserDefaults(suiteName: suite)))
        let host = CountingHost(rootView: Vela.ChatView(feed: feed, input: ChatInputModel(), pin: pin,
                                                        voice: ChatWindowFixture.makeVoice(), onSend: { _, _, _ in }))
        let window = stage(host, size: NSSize(width: 440, height: 580))
        defer { [near, window].forEach { $0.close() } }
        // 刚摆好的那一阵子有几遍正常的排版,主线程忙时来得更晚,所以按拍数、不按时长:旁边走满二十拍、它一次都没有,才算停住。
        // 真在走的话,二十拍里要排十来次,等多少轮都等不到
        var isResting = false
        for _ in 0..<30 where !isResting {
            let before = host.layouts.value
            await pass(clock)
            isResting = host.layouts.value == before
        }
        #expect(isResting, "看不见,却一直在排版")
        let unseen = host.layouts.value
        window.isSeen = true
        #expect(await TestWaits.untilOnMain(within: .seconds(20)) { host.layouts.value > unseen + 10 })
    }
}
