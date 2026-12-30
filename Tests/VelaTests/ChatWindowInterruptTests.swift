import AgentCore
import AppKit
import SessionCore
import StatusSurface
import Testing
@testable import Session
@testable import Vela

/// 动画被打断、发出的那一行换了身份之后列表停在哪儿(docs/design/chat-window.md「动效」),在真窗口里量
@MainActor
@Suite("对话窗口滚动动画被打断", .serialized, .windowTurn, .motionSwitch, .timeLimit(.minutes(5)))
struct ChatWindowInterruptTests {
    /// 手搭上来之后挪了多少(正数朝最末):零位移、往上一点(不到一行字)、往下一点
    @Test("动画走着时手搭上来、没翻出一行字:手离开之后补到底,不停在半路", arguments: [0.0, -12.0, 10.0])
    func catchesUpAfterAHarmlessTouch(delta: Double) async throws {
        try await ChatMotion.run(reduced: false) {
            let script = try MotionScript(rounds: 12)
            try await ChatWindowApprovalProbe.run(feed: script.feed) { probe in
                let track = try await ChatMotion.opened(probe)
                let list = track.list
                var touched = false
                /// 停住时已经记了几拍
                var stopped = 0
                track.onStep = { count in
                    guard count == 4, !touched else { return }
                    touched = true
                    Task { @MainActor in
                        NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: list)
                        if delta != 0 {
                            list.contentView.scroll(to: NSPoint(x: 0, y: list.contentView.bounds.minY + delta))
                            list.reflectScrolledClipView(list.contentView)
                        }
                        stopped = track.offsets.count
                    }
                }
                try script.say("新的一句")
                await probe.settles { touched && abs(track.remaining) < 2 }
                #expect(abs(track.remaining) < 2, "\(track.remaining) \(track.offsets)")
                // 从停住处到最末接着走一段,不是一步跳过去
                let rest = Array(track.offsets.dropFirst(max(0, stopped - 1)))
                let from = rest.first ?? 0, end = rest.last ?? 0
                #expect(rest.filter { $0 > from + 2 && $0 < end - 2 }.count >= 3, "\(rest)")
            }
        }
    }

    @Test("带附件的一句(临时行换成真的那一行):只走一次,列表不跳回去,气泡不重新进场", arguments: [0, 12])
    func replacingTheTemporaryRowDoesNotReplay(rounds: Int) async throws {
        try await ChatMotion.run(reduced: false) {
            let script = try MotionScript(rounds: rounds)
            try await ChatWindowApprovalProbe.run(feed: script.feed) { probe in
                try await Task.sleep(for: .milliseconds(600))
                let list = try #require(probe.list)
                let row = script.feed.addPreparingInput(text: "带图的一句", source: .text, attachments: [], mark: .pending)
                let track = ScrollTrack(list)
                await track.settles(probe, atLeast: 1)
                let pinned = try #require(probe.frame(containing: "带图的一句"))
                track.restart()
                try script.say("带图的一句")
                script.feed.removeLocalRow(row)
                await track.settles(probe, atLeast: 1)
                let start = track.offsets[0]
                #expect(track.offsets.allSatisfy { abs($0 - start) < 2 }, "\(track.offsets)")
                let after = try #require(probe.frame(containing: "带图的一句"))
                #expect(abs(after.minY - pinned.minY) < 2 && abs(after.width - pinned.width) < 1, "\(pinned) \(after)")
            }
        }
    }
}

/// 滚动动画几套测试共用:换「减少动态效果」的开关、等窗口停在底
@MainActor
enum ChatMotion {
    static func run(reduced: Bool, _ body: () async throws -> Void) async throws {
        let system = ReducedMotion.isOn
        defer { ReducedMotion.isOn = system }
        ReducedMotion.isOn = { reduced }
        try await body()
    }

    static func opened(_ probe: ChatWindowApprovalProbe) async throws -> ScrollTrack {
        await probe.settles { (probe.list?.contentView.bounds.minY ?? 0) > 200 }
        try await Task.sleep(for: .milliseconds(500))
        return ScrollTrack(try #require(probe.list))
    }
}
