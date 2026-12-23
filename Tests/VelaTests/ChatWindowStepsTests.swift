import AppKit
import Testing
import TestWaits
@testable import Session
@testable import Vela

/// 对话窗口里的任务卡步骤与工具组,照读屏看得到的件来核:写着什么、点不点得开、点得到的高度
@MainActor
@Suite("ChatWindowSteps", .serialized, .timeLimit(.minutes(3)))
struct ChatWindowStepsTests {
    typealias Step = ChatFeed.TaskEntry.Step

    private func feed(_ messages: [ChatFeed.Kind], tasks: [ChatFeed.TaskEntry] = [], running: Bool = true) -> ChatFeed {
        let feed = ChatFeed()
        tasks.forEach(feed.updateTask)
        if running { feed.turnBegan() }
        feed.messages = messages.enumerated().map { .init(id: $0.offset + 1, kind: $0.element, mark: nil) }
        return feed
    }

    private func height(_ probe: ChatWindowApprovalProbe, _ text: String) throws -> CGFloat {
        try #require(probe.item(text), "\(text)").frame.height
    }

    @Test("收起的卡写着当前这一步;点开逐步列出,成败写得出;点开一步先是真实命令再是输出")
    func cardStepsReadable() async throws {
        let steps = [Step(tool: "run_script", note: "", callID: "c1", detail: "列出桌面", state: .ok),
                     Step(tool: "open_app", note: "失败:找不到这个应用", callID: "c2", detail: "备忘", state: .failed),
                     Step(tool: "type_text", note: "", callID: "c3", detail: "本周完成", state: .running)]
        let feed = feed([.user("看看桌面", .text), .task(taskID: "t1"), .task(taskID: "t2")], tasks: [
            .init(taskID: "t1", kind: "desktop", instruction: "清理桌面", stage: .running, steps: steps, journalID: "j1"),
            .init(taskID: "t2", kind: "desktop", instruction: "查网站", stage: .running, steps: [steps[0]], journalID: "j2"),
        ])
        try await ChatWindowApprovalProbe.run(feed: feed, stepDetail: { "$ \($0) \($1)\n\n退出码 0" }) { probe in
            let collapsed = "任务,清理桌面,进行中,当前:打字 本周完成,已收起"
            await probe.settles { probe.item(collapsed) != nil }
            #expect(probe.item("任务,查网站,进行中,当前:终端 列出桌面,已收起") != nil) // 多件各写各的
            #expect(try height(probe, collapsed) >= 20)
            try await probe.clickWhenReady(collapsed)
            await probe.settles { probe.item("终端,列出桌面,成功,已收起") != nil }
            #expect(probe.item("打开应用,备忘,失败,失败:找不到这个应用,已收起") != nil)
            #expect(probe.item("打字,本周完成,进行中,已收起") != nil)
            #expect(try height(probe, "终端,列出桌面,成功,已收起") >= 20)
            try await probe.clickWhenReady("终端,列出桌面,成功,已收起")
            await probe.settles { probe.item("$ j1 c1\n\n退出码 0") != nil }
            #expect(probe.item("终端,列出桌面,成功,已展开") != nil)
        }
    }

    @Test("审批卡、顶栏过渡、步骤行同屏互不压住:滚到底,最末一步整行在审批卡上方,露着的步骤照样点得开;翻到最上面,第一行从过渡以下开始")
    func stepsClearCoverAndTopFade() async throws {
        let steps = (1...14).map { Step(tool: "run_script", note: "", callID: "c\($0)", detail: "第 \($0) 步", state: $0 == 14 ? .running : .ok) }
        let feed = feed([
            .user("整理一下", .text),
            .tool(callID: "a", name: MainAgentTools.searchToolName, summary: "上次怎么分的", status: .ok("3 条")),
            .tool(callID: "b", name: "mcp__pulse__create_note", summary: "分类办法", status: .ok("好")),
            .task(taskID: "t1"),
        ], tasks: [.init(taskID: "t1", kind: "desktop", instruction: "整理下载目录", stage: .awaitingApproval, steps: steps, journalID: "j1")])
        try await ChatWindowApprovalProbe.run(feed: feed, stepDetail: { "$ \($0) \($1)" }) { probe in
            try await probe.clickWhenReady("任务,整理下载目录,等放行,当前:终端 第 14 步,已收起")
            await probe.ask("t1", "执行命令?\n" + (1...10).map { "echo 第 \($0) 行" }.joined(separator: "\n"))
            await probe.settles { probe.cover != nil }
            let list = try #require(probe.list), cover = try #require(probe.cover)
            probe.scroll(list, to: .maxY)
            await probe.settles { probe.item("终端,第 14 步,进行中,已收起") != nil }
            let last = try #require(probe.item("终端,第 14 步,进行中,已收起")).frame
            #expect(last.maxY <= cover.minY, "\(last) \(cover)")
            try await probe.clickWhenReady("终端,第 13 步,成功,已收起")
            await probe.settles { probe.item("$ j1 c13") != nil }

            probe.scroll(list, to: .minY)
            await probe.settles { probe.item("整理一下") != nil }
            let first = try #require(probe.item("整理一下")).frame, group = try #require(probe.item("已查阅 1 项,已调用工具 1 次,已结束,已收起")).frame
            #expect(first.minY >= list.contentInsets.top && group.minY > first.maxY, "\(first) \(group) \(list.contentInsets.top)")
            #expect(probe.cover == cover)
        }
    }

    @Test("工具组:没闭合时组头写最近一步,闭合后写统计;点开逐条列出,MCP 工具也在里面")
    func toolGroupReadable() async throws {
        let calls: [ChatFeed.Kind] = [
            .user("记一下", .text),
            .tool(callID: "c1", name: MainAgentTools.searchToolName, summary: "上周的会", status: .ok("3 条")),
            .tool(callID: "c2", name: "mcp__pulse__create_note", summary: "周报", status: .failed("没有写权限")),
        ]
        try await ChatWindowApprovalProbe.run(feed: feed(calls)) { probe in
            let live = "调用工具 周报,进行中,已收起"
            await probe.settles { probe.item(live) != nil }
            #expect(try height(probe, live) >= 20)
            try await probe.clickWhenReady(live)
            await probe.settles { probe.item("翻记录,上周的会,成功") != nil }
            #expect(probe.item("调用工具,周报,失败,没有写权限") != nil)
        }
        try await ChatWindowApprovalProbe.run(feed: feed(calls + [.assistant("没记成")])) { probe in
            await probe.settles { probe.item("已查阅 1 项,已调用工具 1 次,已结束,已收起") != nil }
        }
    }
}
