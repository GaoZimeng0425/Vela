import AgentCore
import AppKit
import StatusSurface
import SwiftUI
import Testing
@testable import Session
@testable import Vela

/// 步骤行、工具行、工具组头:写什么、读屏念什么、点得到的地方够不够大
@MainActor
@Suite("步骤行与工具行", .windowTurn, .timeLimit(.minutes(5)))
struct ActivityLineTests {
    typealias Step = ChatFeed.TaskEntry.Step

    private func height(_ view: some View, width: CGFloat = 320) -> CGFloat {
        let host = NSHostingView(rootView: view.frame(width: width))
        host.layoutSubtreeIfNeeded()
        return host.fittingSize.height
    }

    private func text(_ tool: String, _ note: String, _ state: Step.State, detail: String? = nil) -> ActivityText {
        ActivityText(step: Step(tool: tool, note: note, callID: "c", detail: detail, state: state))
    }

    @Test("行首的动作自己说结果;红叉只给执行失败与未执行;无结果写在行尾、没有红叉;读屏照同一套念,不靠图标和颜色分成败")
    func fiveOutcomes() {
        let running = text("run_script", "", .running, detail: "列出桌面")
        #expect(running.line == "正在执行 列出桌面" && !running.isBad && running.spoken(expanded: false) == "正在执行,列出桌面,已收起")
        let done = text("run_script", "退出码 0", .ok, detail: "列出桌面")
        #expect(done.line == "已执行 列出桌面" && !done.isBad && done.trailing.isEmpty && done.reason == nil)
        let failed = text("run_script", "退出码 2:没有这个目录", .failed, detail: "ls /nope")
        #expect(failed.line == "执行失败 ls /nope" && failed.isBad && failed.spoken(expanded: true) == "执行失败,ls /nope,退出码 2:没有这个目录,已展开")
        let refused = text("run_script", "未执行:命令太长", .failed, detail: "echo x")
        #expect(refused.line == "未执行 echo x" && refused.isBad && refused.spoken(expanded: nil) == "未执行,echo x,命令太长")
        let nothing = text("run_script", ToolActivity.noMatch, .ok, detail: "找会议记录")
        #expect(nothing.line == "已执行 找会议记录" && !nothing.isBad && nothing.trailing == "无结果")
        #expect(nothing.spoken(expanded: false) == "已执行,找会议记录,无结果,已收起")
        #expect(text("click", "", .ok).spoken(expanded: nil) == "已点击")
        #expect(text("open_app", "失败:没装这个应用", .failed, detail: "备忘录").reason == "没装这个应用") // 动作已经说了失败
        #expect(ChatToolGroups.spoken("已查阅 3 项", closed: true, open: false) == "已查阅 3 项,已结束,已收起")
    }

    @Test("主 Agent 的工具行同一套:MCP 写 server 与工具,没成的带原因")
    func toolRow() throws {
        let kind = ChatFeed.Kind.tool(callID: "c", name: "mcp__pulse__create_note", summary: "周报", status: .failed("没有写权限"))
        let row = try #require(ActivityText(tool: kind))
        #expect(row.line == "调用失败 pulse / create_note 周报" && row.phase == .failed && row.reason == "没有写权限")
        // 没有可写的说明时不把工具名写两遍
        #expect(text("mcp__pulse__list_notes", "", .ok, detail: "pulse / list_notes").line == "已调用 pulse / list_notes")
        let blocked = ChatFeed.Kind.tool(callID: "c", name: "stop_task", summary: "t-1", status: .failed("未执行:同样的调用刚失败过"))
        #expect(ActivityText(tool: blocked)?.line == "未执行 停止任务 t-1" && ActivityText(tool: blocked)?.reason == "同样的调用刚失败过")
        #expect(ActivityText(tool: .notice("x")) == nil)
    }

    @Test("图标是工具自己的,在跑时也不换;每个认得的工具都有,系统里真有这个符号")
    func symbols() {
        let tools = ["run_script", "wait_script", "stop_script", "look", "read_image", "list_apps", "open_app", "quit_app", "find_control", "click",
                     "type_text", "press_key", "scroll", "run_shortcut", "dispatch_task", "stop_task", "search_history", "edit_memory", "load_skill"]
        for tool in tools {
            let symbol = text(tool, "", .running).symbol
            #expect(symbol == text(tool, "", .ok).symbol && symbol != text("没见过的", "", .ok).symbol, "\(tool)")
            #expect(NSImage(systemSymbolName: symbol, accessibilityDescription: nil) != nil, "\(tool) \(symbol)")
        }
        #expect(text("run_script", "", .ok).symbol == "terminal")
    }

    @Test("步骤行、工具组头、标题行:点得到的高度不小于 20pt")
    func hitHeights() {
        #expect(height(ActivityLine(text: text("look", "", .ok, detail: "标题"), isActive: true)) >= ActivityMetrics.minHitHeight)
        let messages = [1, 2].map { ChatFeed.Message(id: $0, kind: .tool(callID: "c", name: "look", summary: "", status: .ok("")), mark: nil) }
        #expect(height(ToolGroup(messages: messages, closed: true, open: false, toggle: {}, row: { _ in EmptyView() })) >= ActivityMetrics.minHitHeight)
        #expect(ActivityMetrics.minHitHeight >= 20)
    }

    private func card(_ stage: ChatFeed.TaskEntry.Stage, _ steps: [Step]) -> TaskCardRow {
        TaskCardRow(taskID: "t", entry: .init(taskID: "t", kind: "desktop", instruction: "清理桌面", stage: stage, steps: steps), actions: .inert)
    }

    @Test("标题下面固定一行:收着时在跑写当前这一步、结束写统计,展开都写统计;还没有步骤的不出;读屏也念得到当前这一步")
    func summaryLine() {
        let done = Step(tool: "run_script", note: "退出码 0", callID: "a", detail: "看看有什么", state: .ok)
        let live = Step(tool: "run_script", note: "", callID: "c", detail: "列出桌面", state: .running)
        let entry = card(.running, [done, live]).entry, finished = card(.completed, [done]).entry
        #expect(TaskCardSummary(entry: entry, expanded: false) == .step(ActivityText(step: live)))
        guard case .stats(let running)? = TaskCardSummary(entry: entry, expanded: true) else { Issue.record("展开写统计"); return }
        #expect(running.text == "执行 2 命令")
        #expect(TaskCardSummary(entry: finished, expanded: false) == TaskCardSummary(entry: finished, expanded: true))
        guard case .stats(let stats)? = TaskCardSummary(entry: finished, expanded: false) else { Issue.record("结束写统计"); return }
        #expect(stats.text == "已执行 1 命令" && stats.symbol == "terminal")
        #expect(TaskCardSummary(entry: card(.dispatched, []).entry, expanded: false) == nil)
        #expect(height(card(.running, [live])) >= height(card(.running, [])) + ActivityMetrics.minHitHeight)
        #expect(card(.running, [live]).spokenSummary == "任务,清理桌面,进行中,当前:正在执行 列出桌面,已收起")
        #expect(card(.completed, [done]).spokenSummary == "任务,清理桌面,完成,已收起")
    }

    @Test("点开一步是一整段:它当时说的那句话、真实命令、输出;没有那句话不留空行;还没有结果的写明")
    func openedStepText() {
        func plain(_ record: TaskStepRecord) -> String { String(TaskStepLine.text(record).characters) }
        #expect(plain(TaskStepRecord(said: "先看看桌面", input: "$ ls ~/Desktop", output: "退出码 0\na.txt")) == "先看看桌面\n\n$ ls ~/Desktop\n退出码 0\na.txt")
        #expect(plain(TaskStepRecord(input: "$ ls", output: "退出码 0")) == "$ ls\n退出码 0")
        #expect(plain(TaskStepRecord(input: "$ sleep 9")) == "$ sleep 9\n(还没有结果)")
    }

    @Test("说明比动作再淡一档,压在任务卡的底上仍读得清", arguments: [false, true])
    func detailIsReadable(dark: Bool) throws {
        func contrast(_ opacity: Double) throws -> Double {
            let block = Text("█").font(DesignTokens.Typography.body).foregroundStyle(SurfaceColors.secondaryText).opacity(opacity)
                .frame(width: 40, height: 40).background(SurfaceColors.fill)
            return try OffscreenInk.of(block.modifier(GlassCard(castsShadow: false)), size: CGSize(width: 40, height: 40), dark: dark,
                                       in: CGRect(x: 10, y: 10, width: 20, height: 20)).contrast
        }
        let (detail, action) = try (contrast(ActivityMetrics.detailOpacity), contrast(1))
        #expect(detail >= 4.5 && detail < action, "说明 \(detail),动作 \(action)")
    }

    @Test("点不开的行(没有会话记录、早先没记调用号的)与点得开的一样清楚,不被压淡", arguments: [false, true])
    func unopenableRowIsNotDimmed(dark: Bool) throws {
        let text = ActivityText(step: Step(tool: "run_script", note: "退出码 0", callID: "c1", detail: "列出桌面", state: .ok))
        func contrast(journalID: String?) throws -> Double {
            let line = TaskStepLine(text: text, journalID: journalID, callID: "c1", actions: ChatTaskActions(approvals: nil, stop: nil) { _, _ in nil },
                                    open: false) {}
            return try OffscreenInk.of(line.modifier(GlassCard(castsShadow: false)), size: CGSize(width: 240, height: 40), dark: dark,
                                       in: CGRect(x: 26, y: 8, width: 200, height: 24)).contrast // 图标以外的字
        }
        let (shut, openable) = try (contrast(journalID: nil), contrast(journalID: "j1"))
        #expect(abs(shut - openable) < 0.2 && shut >= 4.5, "点不开的 \(shut),点得开的 \(openable)")
    }

    @Test("步骤多了先露最近 16 步;点开着的不折进去;点「前面还有 N 步」全展开")
    func foldsEarlierSteps() {
        #expect(TaskStepFold.firstShown(count: 16, opened: [], showsAll: false) == 0)
        #expect(TaskStepFold.firstShown(count: 20, opened: [], showsAll: false) == 4)
        #expect(TaskStepFold.firstShown(count: 20, opened: [2, 9], showsAll: false) == 2)
        #expect(TaskStepFold.firstShown(count: 20, opened: [], showsAll: true) == 0)
        #expect(TaskStepFold.firstShown(count: 0, opened: [], showsAll: false) == 0)
    }
}
