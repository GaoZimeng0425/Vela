import AppKit
import Testing
import TestWaits
@testable import Session
@testable import Vela

/// 对话窗口里的任务卡步骤与工具组,照读屏看得到的件来核:写着什么、点不点得开、点得到的高度
@MainActor
@Suite("ChatWindowSteps", .serialized, .windowTurn, .timeLimit(.minutes(5)))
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

    @Test("标题是唯一的开关:收着时下面一行写当前这一步(点不动),点开标题一次就看到统计与全部步骤;点开一步依次是那句话、命令、输出")
    func cardStepsReadable() async throws {
        let steps = [Step(tool: "run_script", note: "退出码 0", callID: "c1", detail: "列出桌面", state: .ok),
                     Step(tool: "open_app", note: "失败:找不到这个应用", callID: "c2", detail: "备忘", state: .failed),
                     Step(tool: "type_text", note: "", callID: "c3", detail: "本周完成", state: .running)]
        let feed = feed([.user("看看桌面", .text), .task(taskID: "t1"), .task(taskID: "t2")], tasks: [
            .init(taskID: "t1", kind: "desktop", instruction: "清理桌面", stage: .running, steps: steps, journalID: "j1"),
            .init(taskID: "t2", kind: "desktop", instruction: "查网站", stage: .completed, steps: [steps[0]], journalID: "j2"),
        ])
        let detail: @Sendable (String, String) async -> TaskStepRecord? = { .init(said: "先看看桌面", input: "$ \($0) \($1)", output: "退出码 0") }
        try await ChatWindowApprovalProbe.run(feed: feed, stepDetail: detail) { probe in
            let title = "任务,清理桌面,进行中,当前:正在打字 本周完成"
            await probe.settles { probe.item(title + ",已收起") != nil }
            #expect(probe.item("正在打字,本周完成") != nil && probe.item("执行 3 命令") == nil)
            #expect(probe.item("任务,查网站,完成,已收起") != nil && probe.item("已执行 1 命令") != nil) // 多件各写各的;结束的写统计
            #expect(try height(probe, title + ",已收起") >= 20)
            try await probe.clickWhenReady(title + ",已收起")
            await probe.settles { probe.item("已执行,列出桌面,已收起") != nil }
            #expect(probe.item(title + ",已展开") != nil && probe.item("执行 3 命令") != nil)
            #expect(probe.item("打开应用失败,备忘,找不到这个应用,已收起") != nil)
            #expect(probe.item("正在打字,本周完成,已收起") != nil)
            #expect(try height(probe, "已执行,列出桌面,已收起") >= 20)
            // 统计那一行不是按钮:点它没有反应
            probe.click(try #require(probe.item("执行 3 命令")))
            probe.refresh()
            #expect(probe.item(title + ",已展开") != nil)
            try await probe.clickWhenReady("已执行,列出桌面,已收起")
            await probe.settles { probe.item("先看看桌面\n\n$ j1 c1\n退出码 0") != nil }
            #expect(probe.item("已执行,列出桌面,已展开") != nil)
            // 结束了的那件:点标题也看得出变化
            try await probe.clickWhenReady("任务,查网站,完成,已收起")
            await probe.settles { probe.items.filter { $0.text == "已执行,列出桌面,已收起" }.count == 1 }
        }
    }

    @Test("卡展开后,步骤下面的任务说明与最后一步隔开一档,看着不像又一步")
    func instructionStandsApartFromSteps() async throws {
        let steps = (1...2).map { Step(tool: "look", note: "", callID: "c\($0)", detail: "第 \($0) 步", state: .ok) }
        let instruction = "把下载目录里上个月的截图按日期分进文件夹,重名的先别动,分完把每个文件夹里有几张告诉我"
        let feed = feed([.user("整理截图", .text), .task(taskID: "t1")], tasks: [
            .init(taskID: "t1", kind: "desktop", instruction: instruction, stage: .completed, steps: steps, journalID: "j1"),
        ], running: false)
        try await ChatWindowApprovalProbe.run(feed: feed) { probe in
            try await probe.clickWhenReady("任务,\(instruction),完成,已收起")
            await probe.settles { probe.item("已看屏幕,第 2 步,已收起") != nil && probe.item(instruction) != nil }
            let first = try #require(probe.item("已看屏幕,第 1 步,已收起")).frame, last = try #require(probe.item("已看屏幕,第 2 步,已收起")).frame
            let about = try #require(probe.item(instruction)).frame
            #expect(about.minY - last.maxY >= last.minY - first.maxY + 8, "步与步 \(last.minY - first.maxY),说明 \(about.minY - last.maxY)")
        }
    }

    @Test("超过 16 步:先露最近 16 步,上面一行「前面还有 4 步」,点了全展开")
    func earlierStepsFold() async throws {
        let steps = (1...20).map { Step(tool: "look", note: "", callID: "c\($0)", detail: "第 \($0) 步", state: .ok) }
        let feed = feed([.user("看看", .text), .task(taskID: "t1")], tasks: [
            .init(taskID: "t1", kind: "desktop", instruction: "看一遍", stage: .completed, steps: steps, journalID: "j1"),
        ], running: false)
        try await ChatWindowApprovalProbe.run(feed: feed) { probe in
            try await probe.clickWhenReady("任务,看一遍,完成,已收起")
            let more = "前面还有 4 步,全部展开"
            await probe.settles { probe.item(more) != nil }
            #expect(probe.item("已看屏幕,第 4 步,已收起") == nil && probe.item("已看屏幕,第 5 步,已收起") != nil)
            try await probe.clickWhenReady(more)
            await probe.settles { probe.item("已看屏幕,第 1 步,已收起") != nil }
            #expect(probe.item(more) == nil && probe.item("已看屏幕,第 20 步,已收起") != nil)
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
        try await ChatWindowApprovalProbe.run(feed: feed, stepDetail: { .init(input: "$ \($0) \($1)", output: "好") }) { probe in
            try await probe.clickWhenReady("任务,整理下载目录,等放行,当前:正在执行 第 14 步,已收起")
            await probe.ask("t1", "执行命令?\n" + (1...10).map { "echo 第 \($0) 行" }.joined(separator: "\n"))
            await probe.settles { probe.cover != nil }
            let list = try #require(probe.list), cover = try #require(probe.cover)
            // 展开有动画:内容的高不再变了才滚得到底。没走完就滚会停在半路,要点的那一步落到「回到最新」或审批卡底下
            var heights: [CGFloat] = []
            await probe.settles {
                probe.scroll(list, to: .maxY)
                heights.append(list.documentView?.frame.height ?? 0)
                return probe.item("正在执行,第 14 步,已收起") != nil && heights.count > 6 && Set(heights.suffix(6)).count == 1
            }
            let short = (list.documentView?.frame.height ?? 0) + list.contentInsets.bottom - list.contentView.bounds.maxY
            #expect(abs(short) < 2, "离底还有 \(short)")
            let last = try #require(probe.item("正在执行,第 14 步,已收起")).frame
            #expect(last.maxY <= cover.minY, "\(last) \(cover)")
            try await probe.clickWhenReady("已执行,第 13 步,已收起")
            await probe.settles { probe.item("$ j1 c13\n好") != nil }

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
            let live = "调用失败 pulse / create_note 周报,进行中,已收起"
            await probe.settles { probe.item(live) != nil }
            #expect(try height(probe, live) >= 20)
            try await probe.clickWhenReady(live)
            await probe.settles { probe.item("已翻记录,上周的会") != nil }
            #expect(probe.item("调用失败 pulse / create_note,周报,没有写权限") != nil)
        }
        try await ChatWindowApprovalProbe.run(feed: feed(calls + [.assistant("没记成")])) { probe in
            await probe.settles { probe.item("已查阅 1 项,已调用工具 1 次,已结束,已收起") != nil }
        }
    }
}
