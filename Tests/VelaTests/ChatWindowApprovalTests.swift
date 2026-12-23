import AgentCore
import AppKit
import Testing
import TestWaits
@testable import Session
@testable import Vela

/// 对话窗口的审批卡盖在输入卡片上(ADR-0021 第 13 条):摆在哪、什么时候收、几件一起等时怎么轮。
/// 在真窗口里按读屏看得到的位置量
@MainActor
@Suite("对话窗口审批卡", .serialized, .timeLimit(.minutes(2))) // 逐条跑:理由见 ChatWindowApprovalProbe
struct ChatWindowApprovalTests {
    /// 输入卡片离窗口左、右、下三边的空
    private let margin: CGFloat = 12
    private let longCommand = "执行命令?\n" + (1...40).map { "echo 第 \($0) 行" }.joined(separator: "\n")

    private func feed(_ tasks: [(id: String, instruction: String)]) -> ChatFeed {
        let feed = ChatFeed()
        for task in tasks {
            feed.updateTask(.init(taskID: task.id, kind: "desktop", instruction: task.instruction, stage: .awaitingApproval))
        }
        return feed
    }

    /// 输入卡片在窗口里的位置(没盖着时按输入框量;左、右、下三边的空是定的)
    private func composer(_ probe: ChatWindowApprovalProbe) throws -> CGRect {
        let field = try #require(ChatWindowFixture.scrollViews(in: probe.window).first { $0.view.documentView is NSTextView }).frame
        let size = try #require(probe.window.contentView).bounds.size
        let top = field.minY - ChatStyle.composerTopInset
        return CGRect(x: margin, y: top, width: size.width - margin * 2, height: size.height - margin - top)
    }

    private func expectOver(_ composer: CGRect, _ cover: CGRect, sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(abs(cover.minX - composer.minX) < 0.5 && abs(cover.maxX - composer.maxX) < 0.5, "\(cover) \(composer)", sourceLocation: sourceLocation)
        #expect(abs(cover.maxY - composer.maxY) < 0.5, "\(cover) \(composer)", sourceLocation: sourceLocation)
        #expect(cover.height >= composer.height - 0.5, "\(cover) \(composer)", sourceLocation: sourceLocation)
    }

    @Test("有审批在等:审批卡占住输入卡片的位置,左右边、底边一致,不比它矮;输入卡片看不见。草稿六行也一样", arguments: [1, 6])
    func coversComposer(draftLines: Int) async throws {
        try await ChatWindowApprovalProbe.run(feed: feed([("t1", "整理下载目录")])) { probe in
            probe.controller.input.draft = Array(repeating: "字", count: draftLines).joined(separator: "\n")
            await probe.settles { (probe.inputView?.enclosingScrollView?.frame.height ?? 0) > (draftLines > 1 ? 80 : 20) }
            let composer = try composer(probe)
            #expect(probe.item("发送") != nil && probe.composerOpacity == 1)
            await probe.ask("t1", "⌘Q 会退出当前应用,确认吗?", scope: nil)
            await probe.settles { probe.cover != nil && probe.composerOpacity == 0 }
            expectOver(composer, try #require(probe.cover))
            #expect(probe.item("发送") == nil && probe.item("给 Vela 发消息") == nil) // 读屏也读不到盖着的
            #expect(probe.item("整理下载目录") != nil) // 写清是哪一件在问
        }
    }

    @Test("列表滚到哪儿,审批卡都在原处")
    func staysPutWhileScrolling() async throws {
        try await ChatWindowApprovalProbe.run(feed: ChatWindowFixture.conversation(rounds: 16)) { probe in
            await probe.ask("t1")
            await probe.settles { probe.cover != nil }
            let before = try #require(probe.cover)
            let list = try #require(ChatWindowFixture.scrollViews(in: probe.window).max { $0.frame.height < $1.frame.height }).view
            for y: CGFloat in [0, 300, 700] {
                list.contentView.scroll(to: NSPoint(x: 0, y: y))
                list.reflectScrolledClipView(list.contentView)
                await probe.settles { abs(list.contentView.bounds.minY - y) < 100 }
                #expect(probe.cover == before, "滚到 \(y)")
            }
        }
    }

    enum Ending: String, CaseIterable { case deny, allow, always, phone, panel, stopped, timedOut }

    @Test("怎么答完都收走:草稿逐字还在,输入卡片原样露出来", arguments: Ending.allCases)
    func leavesAfterAnswer(ending: Ending) async throws {
        try await ChatWindowApprovalProbe.run(timeout: ending == .timedOut ? .milliseconds(400) : .seconds(1_800)) { probe in
            let draft = "周报先别发,\n等我看完第二条 /new"
            probe.controller.input.draft = draft
            let task = await probe.ask("t1")
            await probe.settles { probe.cover != nil }
            switch ending {
            case .deny: try await probe.clickWhenReady("拒绝")
            case .allow: try await probe.clickWhenReady("放行")
            case .always: try await probe.clickWhenReady("始终允许")
            case .phone, .panel: // 状态浮窗上答的也是这一个口,记成 Mac
                let waiting = try #require(probe.approvals.pending.first)
                probe.approvals.answer(requestID: waiting.requestID, decision: .allowed, from: ending == .phone ? .phone : .mac)
            case .stopped: task.cancel()
            case .timedOut: break
            }
            let expected: Approval = switch ending {
            case .allow, .phone, .panel: .allowed
            case .always: .always
            case .deny, .stopped, .timedOut: .denied
            }
            #expect(await probe.answer(task) == expected)
            await probe.settles { probe.cover == nil && probe.composerOpacity == 1 }
            #expect(probe.controller.input.draft == draft)
            #expect(probe.inputView?.string == draft)
            #expect(probe.item("发送") != nil)
        }
    }

    @Test("两件一起等:先出最早的那件,写着还有 1 件;答完换第二件,不再写")
    func queuesOldestFirst() async throws {
        try await ChatWindowApprovalProbe.run(feed: feed([("t1", "整理下载目录"), ("t2", "导出这个月的账单")])) { probe in
            let first = await probe.ask("t1")
            let second = await probe.ask("t2")
            await probe.settles { probe.item("整理下载目录") != nil && probe.item("还有 1 件在等") != nil }
            #expect(probe.item("导出这个月的账单") == nil)
            try await probe.clickWhenReady("放行")
            #expect(await probe.answer(first) == .allowed)
            await probe.settles { probe.item("导出这个月的账单") != nil && probe.item("还有 1 件在等") == nil }
            #expect(probe.item("整理下载目录") == nil)
            try await probe.clickWhenReady("拒绝")
            #expect(await probe.answer(second) == .denied)
            await probe.settles { probe.cover == nil }
        }
    }

    @Test("40 行的命令:卡长到离窗口顶边 12 为止,三个按钮与范围说明都在卡里看得见;窗口缩到最小(360 见方)也一样",
          arguments: [NSSize(width: 360, height: 360), NSSize(width: 440, height: 580)])
    func longCommandKeepsButtonsVisible(size: NSSize) async throws {
        try await ChatWindowApprovalProbe.run(size: size) { probe in
            await probe.ask("t1", longCommand)
            await probe.settles { probe.cover != nil && probe.item("放行") != nil }
            let cover = try #require(probe.cover)
            let height = try #require(probe.window.contentView).bounds.height // 系统给隐藏的标题栏另加了一截,比给的高
            #expect(abs(cover.minY - margin) < 0.5 && abs(cover.maxY - (height - margin)) < 0.5, "\(cover)")
            for text in ["拒绝", "始终允许", "放行", "「始终允许」会记住:命令头「git status」"] {
                let frame = try #require(probe.item(text), "\(text)").frame
                #expect(frame.height > 8 && cover.contains(frame), "\(text) \(frame) \(cover)")
            }
        }
    }

    @Test("列表里不再出按钮:任务卡只留「等放行」徽标,主 Agent 那一轮末尾照旧是「进行中」", arguments: ["t1", AgentProfile.mainID])
    func listHasNoButtons(asker: String) async throws {
        let feed = feed([("t1", "整理下载目录")])
        feed.turnBegan() // 先开轮:它会照会话重算一遍列表
        feed.messages = [ChatFeed.Message(id: 1, kind: .user("帮我整理一下", .text), mark: nil),
                         ChatFeed.Message(id: 2, kind: .task(taskID: "t1"), mark: nil)]
        try await ChatWindowApprovalProbe.run(feed: feed) { probe in
            await probe.settles { probe.item("进行中") != nil }
            await probe.ask(asker)
            await probe.settles { probe.cover != nil }
            let cover = try #require(probe.cover)
            for text in ["拒绝", "始终允许", "放行"] {
                let buttons = probe.items.filter { $0.text == text }
                #expect(buttons.count == 1 && buttons.allSatisfy { cover.contains($0.frame) }, "\(text) \(buttons)")
            }
            #expect(probe.items.contains { $0.text.contains("等放行") && !cover.intersects($0.frame) })
            #expect(probe.item("进行中") != nil)
            if asker == AgentProfile.mainID { #expect(probe.item("主 Agent") != nil) }
        }
    }
}
