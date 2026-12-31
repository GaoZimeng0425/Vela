import AgentCore
import AppKit
import StatusSurface
import Testing
@testable import Session
@testable import Vela

/// 对话窗口左侧的用户消息指示条(docs/design/chat-window.md「消息指示条」)在真窗口里:出不出、摆在哪、点了停在哪、当前是哪一条
@MainActor
@Suite("对话窗口消息指示条", .serialized, .windowTurn, .motionSwitch, .timeLimit(.minutes(5))) // 逐条跑:理由见 ChatWindowApprovalProbe
struct ChatWindowRailTests {
    private static let prefix = "跳到:"

    private func ticks(_ probe: ChatWindowApprovalProbe) -> [ChatWindowApprovalProbe.Item] {
        probe.items.filter { $0.text.hasPrefix(Self.prefix) }.sorted { $0.frame.minY < $1.frame.minY }
    }

    private func tick(_ probe: ChatWindowApprovalProbe, _ round: Int) throws -> ChatWindowApprovalProbe.Item {
        try #require(ticks(probe).first { $0.text.hasPrefix("\(Self.prefix)第 \(round) 句") }, "\(ticks(probe).map(\.text))")
    }

    private func rail(_ probe: ChatWindowApprovalProbe) throws -> MessageRailModel {
        func find(_ view: NSView) -> MessageRailAnchorView? {
            (view as? MessageRailAnchorView) ?? view.subviews.lazy.compactMap(find).first
        }
        return try #require(probe.window.contentView.flatMap(find)?.model)
    }

    private func opened(_ probe: ChatWindowApprovalProbe) async throws -> NSScrollView {
        await probe.settles { (probe.list?.contentView.bounds.minY ?? 0) > 200 && ticks(probe).count > 1 }
        try await Task.sleep(for: .milliseconds(500))
        return try #require(probe.list)
    }

    /// 这一轮的顶离可视范围的顶还差多远(0 = 正停在顶栏底下);没排出来是 nil(轮询时会遇到,不能在这儿记失败)
    private func gap(_ probe: ChatWindowApprovalProbe, _ round: Int) throws -> CGFloat? {
        let list = try #require(probe.list), model = try rail(probe)
        let mark = try #require(model.marks.items.first { $0.summary.hasPrefix("第 \(round) 句") })
        return model.top(of: mark.id, in: list).map { $0 - (list.contentView.bounds.minY + list.contentInsets.top) }
    }

    private func isAtTop(_ probe: ChatWindowApprovalProbe, _ round: Int) -> Bool {
        (try? gap(probe, round)).flatMap(\.self).map { abs($0) < 1.5 } == true
    }

    private func remaining(_ list: NSScrollView) -> CGFloat {
        (list.documentView?.frame.height ?? 0) + list.contentInsets.bottom - list.contentView.bounds.maxY
    }

    @Test("一句话没有指示条;两句起,一句一条,贴左边、在可视的对话区里竖向居中,旁边照旧点得到列表")
    func oneTickPerMessage() async throws {
        try await ChatMotion.run(reduced: true) {
            try await ChatWindowApprovalProbe.run(feed: ChatWindowFixture.conversation(rounds: 1)) { probe in
                try await Task.sleep(for: .milliseconds(500))
                #expect(ticks(probe).isEmpty)
            }
            try await ChatWindowApprovalProbe.run(feed: ChatWindowFixture.conversation(rounds: 5)) { probe in
                await probe.settles { ticks(probe).count == 5 }
                let marks = ticks(probe), list = try #require(probe.list)
                #expect(marks.map { String($0.text.dropFirst(Self.prefix.count).prefix(5)) } == (0..<5).map { "第 \($0) 句" })
                let column = marks.reduce(marks[0].frame) { $0.union($1.frame) }
                #expect(column.minX >= 0 && column.maxX <= MessageRail.width + 1, "\(column)")
                #expect(marks.allSatisfy { $0.frame.width >= MessageRail.width - 1 && $0.frame.height >= MessageRail.minPitch - 0.5 }, "\(marks.map(\.frame))")
                let field = try #require(ChatWindowFixture.scrollViews(in: probe.window).first { $0.view.documentView is NSTextView }).frame
                let bottom = field.minY - ChatStyle.composerTopInset
                let top = bottom - (list.frame.height - list.contentInsets.top - list.contentInsets.bottom)
                #expect(abs(column.midY - (top + bottom) / 2) < 2, "\(column) \(top) \(bottom)")
                let root = try #require(probe.window.contentView?.superview)
                let beside = NSPoint(x: column.maxX + 16, y: probe.window.frame.height - column.midY)
                #expect(root.hitTest(beside)?.isDescendant(of: list) == true)
            }
        }
    }

    @Test("点一条:那句话停在可视范围顶上,停止跟底、出「回到最新」,当前那一条是它;新回复来了不动")
    func jumpsToTheMessage() async throws {
        try await ChatMotion.run(reduced: true) {
            let script = try MotionScript(rounds: 30)
            try await ChatWindowApprovalProbe.run(feed: script.feed) { probe in
                let list = try await opened(probe)
                let model = try rail(probe)
                // 第 1 轮离得远、没排出来过;再点一条近的
                for round in [1, 3] {
                    probe.click(try tick(probe, round))
                    await probe.settles { isAtTop(probe, round) }
                    try await Task.sleep(for: .milliseconds(400))
                    #expect(isAtTop(probe, round))
                    #expect(model.currentID == model.marks.items[round].id)
                }
                await probe.settles { probe.item("回到最新") != nil }
                let stayed = list.contentView.bounds.minY
                try script.reply("又来了一段回复")
                try await Task.sleep(for: .milliseconds(400))
                #expect(list.contentView.bounds.minY == stayed)
            }
        }
    }

    @Test("当前那一条:停在底时是最后一句;往上翻按可视范围顶上那一行算,翻到顶是第一句")
    func currentFollowsScrolling() async throws {
        try await ChatMotion.run(reduced: true) {
            try await ChatWindowApprovalProbe.run(feed: ChatWindowFixture.conversation(rounds: 12)) { probe in
                let list = try await opened(probe)
                let model = try rail(probe)
                await probe.settles { model.currentID == model.marks.items[11].id }
                #expect(try #require(try gap(probe, 11)) > 2, "最后一轮没到顶上,亮它靠的是停在底")
                ScrollGlide.place(list, at: list.contentView.bounds.minY - 200)
                await probe.settles { model.currentID != model.marks.items[11].id }
                let shown = try #require(model.marks.items.firstIndex { $0.id == model.currentID })
                let above = try #require(try gap(probe, shown)), below = try #require(try gap(probe, shown + 1))
                #expect(above <= 2 && below > 2, "\(shown) \(above) \(below)")
                probe.scroll(list, to: .minY)
                await probe.settles { model.currentID == model.marks.items[0].id }
            }
        }
    }

    @Test("跟着底走的时候,发一句、回复一段段写长,亮的一直是最后一条")
    func streamingKeepsTheLastMarked() async throws {
        try await ChatMotion.run(reduced: true) {
            let script = try MotionScript(rounds: 12)
            try await ChatWindowApprovalProbe.run(feed: script.feed) { probe in
                let list = try await opened(probe)
                let model = try rail(probe)
                try script.say("新的一句")
                await probe.settles { model.marks.items.count == 13 && model.currentID == model.marks.items[12].id }
                for _ in 0..<4 {
                    try script.reply(String(repeating: "又写长了一段,要占好几行。", count: 12))
                    try await Task.sleep(for: .milliseconds(300))
                    #expect(model.currentID == model.marks.items[12].id)
                }
                await probe.settles { abs(remaining(list)) < 2 }
                #expect(model.currentID == model.marks.items[12].id && probe.item("回到最新") == nil)
            }
        }
    }

    @Test("内容不满一屏:停在最新,亮最后一句")
    func shortConversationMarksTheLast() async throws {
        try await ChatMotion.run(reduced: true) {
            try await ChatWindowApprovalProbe.run(feed: ChatWindowFixture.conversation(rounds: 2),
                                                  size: NSSize(width: 440, height: 800)) { probe in
                await probe.settles { ticks(probe).count == 2 }
                let model = try rail(probe)
                await probe.settles { model.currentID == model.marks.items[1].id }
                try await Task.sleep(for: .milliseconds(400))
                #expect(model.currentID == model.marks.items[1].id)
            }
        }
    }

    @Test("跳到最后一轮:停到底,跟底不受影响")
    func jumpingToTheLastKeepsFollowing() async throws {
        try await ChatMotion.run(reduced: true) {
            let script = try MotionScript(rounds: 12)
            try await ChatWindowApprovalProbe.run(feed: script.feed) { probe in
                let list = try await opened(probe)
                probe.click(try tick(probe, 2))
                await probe.settles { probe.item("回到最新") != nil }
                // 倒数第二条后面太短、停下时已在底:亮最后一条
                let near = try rail(probe)
                probe.click(try tick(probe, 10))
                await probe.settles { abs(remaining(list)) < 2 && near.currentID == near.marks.items[11].id }
                probe.click(try tick(probe, 2))
                await probe.settles { probe.item("回到最新") != nil && near.currentID == near.marks.items[2].id }
                probe.click(try tick(probe, 11))
                await probe.settles { abs(remaining(list)) < 2 && probe.item("回到最新") == nil }
                let model = try rail(probe)
                await probe.settles { model.currentID == model.marks.items[11].id }
                try script.reply(String(repeating: "又来了一段很长的回复,要占好几行。", count: 20))
                await probe.settles { abs(remaining(list)) < 2 && list.contentView.bounds.minY > 200 }
            }
        }
    }

    @Test("很多句:只露当前附近的一段,整列不超过可视区的六成;翻到顶露的是开头那几条")
    func windowsWhenTooMany() async throws {
        try await ChatMotion.run(reduced: true) {
            try await ChatWindowApprovalProbe.run(feed: ChatWindowFixture.conversation(rounds: 60)) { probe in
                let list = try await opened(probe)
                let visible = list.frame.height - list.contentInsets.top - list.contentInsets.bottom
                let marks = ticks(probe)
                #expect(marks.count < 60 && marks.count > 10, "\(marks.count)")
                let column = marks.reduce(marks[0].frame) { $0.union($1.frame) }
                #expect(column.height <= visible * MessageRail.heightShare + 1, "\(column) \(visible)")
                await probe.settles {
                    probe.scroll(list, to: .minY) // 更早的一段段接上来,要接着翻
                    return ticks(probe).first?.text.hasPrefix("\(Self.prefix)第 0 句") == true
                }
            }
        }
    }

    @Test("跳的路上发出一句:改走到最末,亮新发的那句,不接着跳过去")
    func sendingCancelsTheJump() async throws {
        try await ChatMotion.run(reduced: false) {
            let script = try MotionScript(rounds: 30)
            try await ChatWindowApprovalProbe.run(feed: script.feed) { probe in
                let list = try await opened(probe)
                let model = try rail(probe)
                probe.click(try tick(probe, 1))
                try script.say("新的一句")
                await probe.settles { model.marks.items.count == 31 }
                await probe.settles { abs(remaining(list)) < 2 && model.currentID == model.marks.items[30].id }
                try await Task.sleep(for: .milliseconds(600))
                #expect(model.currentID == model.marks.items[30].id && probe.item("回到最新") == nil)
                #expect(abs(remaining(list)) < 2, "取消掉的那一程不该再把列表带走:\(remaining(list))")
            }
        }
    }

    @Test("开着动效:平滑滚过去,一路往上不回跳,停准")
    func glidesUpwards() async throws {
        try await ChatMotion.run(reduced: false) {
            try await ChatWindowApprovalProbe.run(feed: ChatWindowFixture.conversation(rounds: 30)) { probe in
                _ = try await opened(probe)
                let model = try rail(probe)
                let clicked = model.marks.items[1].id
                probe.click(try tick(probe, 1))
                #expect(model.currentID == clicked, "一点就认它,不等滚到")
                let track = ScrollTrack(try #require(probe.list))
                var onTheWay: [Int?] = []
                track.onStep = { _ in onTheWay.append(model.currentID) }
                await probe.settles { isAtTop(probe, 1) }
                #expect(!onTheWay.isEmpty && onTheWay.allSatisfy { $0 == clicked }, "\(onTheWay)")
                try await Task.sleep(for: .milliseconds(500))
                #expect(isAtTop(probe, 1), "\(track.offsets)")
                let last = try #require(track.offsets.last)
                // 先跳近(一屏内),最后这一段逐拍走
                let near = track.offsets.filter { $0 > last + 2 && $0 < last + track.list.frame.height }
                #expect(near.count >= 3, "\(track.offsets)")
                #expect(zip(near, near.dropFirst()).allSatisfy { $1 <= $0 + 0.5 }, "\(track.offsets)")
            }
        }
    }
}
