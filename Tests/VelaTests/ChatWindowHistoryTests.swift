import AppKit
import Testing
@testable import AgentCore
@testable import Session
@testable import Vela

/// 长对话的消息列表:停在哪儿,那儿都得有内容;往上翻接得上更早的,翻回底部又收回去
@MainActor
@Suite("对话窗口长对话", .serialized, .windowTurn, .motionSwitch, .timeLimit(.minutes(5))) // 逐条跑:理由见 ChatWindowApprovalProbe
struct ChatWindowHistoryTests {
    private static let long = """
    ## 结论

    - 周一到周三一共记了 12 条,其中 3 条是会议纪要
    - 周四之后没有新的记录

    ```swift
    let a = 1
    let b = 2
    ```

    最后一段是收尾:如果要我把这些整理成一篇周记,说一声就行。再补一些字让它占够两三行的高度,看看排版。
    """

    enum Ending: CaseIterable { case foldsWhileReading, shortTurns }

    @Test("长对话不出空白:往上翻着看时一轮跑完、过程收起;末尾连着来几轮很短的", arguments: Ending.allCases)
    func neverBlank(_ ending: Ending) async throws {
        try await ChatMotion.run(reduced: false) {
            let script = try MotionScript(rounds: 0)
            for index in 0..<30 {
                try script.say("第 \(index) 句")
                for _ in 0...(index % 3) { try script.reply(Self.long) }
            }
            try await ChatWindowApprovalProbe.run(feed: script.feed) { probe in
                let list = try await ChatMotion.opened(probe).list
                switch ending {
                case .foldsWhileReading:
                    script.feed.turnBegan()
                    try script.say("干活")
                    for _ in 0..<25 { try script.reply(Self.long) }
                    try await Task.sleep(for: .seconds(1.5))
                    ScrollGlide.place(list, at: list.contentView.bounds.minY - 1500)
                    try await Task.sleep(for: .milliseconds(600))
                    try script.reply("好了。")
                    script.feed.endTurn(.done, reason: nil)
                case .shortTurns:
                    for index in 0..<3 {
                        try script.say("短 \(index)")
                        try script.reply("嗯")
                    }
                }
                try await Task.sleep(for: .seconds(2))
                #expect(covered(probe, list) > 0.5, "可视范围里几乎没有内容:\(covered(probe, list))")
            }
        }
    }

    @Test("往上翻接着出更早的,正看着的那几行不动;翻回底部只留最近的,还停在底")
    func earlierTurnsLoadInPlace() async throws {
        try await ChatMotion.run(reduced: true) {
            let script = try MotionScript(rounds: 60)
            try await ChatWindowApprovalProbe.run(feed: script.feed) { probe in
                let track = try await ChatMotion.opened(probe)
                let list = track.list
                #expect(top(probe, list, round: 0) == nil && top(probe, list, round: 59) != nil)
                ScrollGlide.place(list, at: 200)
                let before = try #require(top(probe, list, round: 32))
                await probe.settles { top(probe, list, round: 28) != nil }
                try await Task.sleep(for: .milliseconds(300))
                #expect(abs(try #require(top(probe, list, round: 32)) - before) < 1.5)
                #expect(probe.item("回到最新") != nil)

                await probe.settles {
                    probe.scroll(list, to: .minY)
                    return top(probe, list, round: 0) != nil
                }
                probe.scroll(list, to: .maxY)
                await probe.settles { top(probe, list, round: 0) == nil && abs(track.remaining) < 2 }
                try script.reply(Self.long)
                await probe.settles { abs(track.remaining) < 2 && covered(probe, list) > 0.5 }
                #expect(probe.item("回到最新") == nil)
            }
        }
    }

    // MARK: - 量

    private func anchors(_ probe: ChatWindowApprovalProbe, _ list: NSScrollView) -> [MessageRailAnchorView] {
        func find(_ view: NSView) -> [MessageRailAnchorView] {
            (view as? MessageRailAnchorView).map { [$0] } ?? view.subviews.flatMap(find)
        }
        return (probe.window.contentView.map(find) ?? []).filter { $0.isLaidOut(in: list) }
    }

    /// 可视范围里有几成高度被排出来的轮盖着
    private func covered(_ probe: ChatWindowApprovalProbe, _ list: NSScrollView) -> CGFloat {
        let clip = list.contentView.bounds
        let top = clip.minY + list.contentInsets.top, bottom = clip.maxY - list.contentInsets.bottom
        return anchors(probe, list).reduce(0) { sum, anchor in
            let start = anchor.top(in: list)
            return sum + max(0, min(bottom, start + anchor.bounds.height) - max(top, start))
        } / (bottom - top)
    }

    /// 第 `round` 轮的顶在可视范围里的位置;没排出来是 nil
    private func top(_ probe: ChatWindowApprovalProbe, _ list: NSScrollView, round: Int) -> CGFloat? {
        let all = anchors(probe, list)
        guard let mark = all.first?.model.marks.items.first(where: { $0.summary.hasPrefix("第 \(round) 句") }) else { return nil }
        return all.first { $0.turn == mark.id }.map { $0.top(in: list) - list.contentView.bounds.minY }
    }
}
