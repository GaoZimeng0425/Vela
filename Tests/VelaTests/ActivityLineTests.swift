import AppKit
import SwiftUI
import Testing
@testable import Session
@testable import Vela

/// 步骤行、工具行、工具组头:写什么、读屏念什么、点得到的地方够不够大
@MainActor
@Suite("步骤行与工具行", .timeLimit(.minutes(1)))
struct ActivityLineTests {
    typealias Step = ChatFeed.TaskEntry.Step

    private func height(_ view: some View, width: CGFloat = 320) -> CGFloat {
        let host = NSHostingView(rootView: view.frame(width: width))
        host.layoutSubtreeIfNeeded()
        return host.fittingSize.height
    }

    @Test("读屏念出动作、说明、状态、原因与展开没有,不靠图标和颜色分成败")
    func spoken() {
        let running = ActivityText(step: Step(tool: "run_script", note: "", callID: "c", detail: "列出桌面", state: .running))
        #expect(running.spoken(expanded: false) == "终端,列出桌面,进行中,已收起")
        let failed = ActivityText(step: Step(tool: "run_script", note: "退出码 2:没有这个目录", callID: "c", detail: "ls /nope", state: .failed))
        #expect(failed.spoken(expanded: true) == "终端,ls /nope,失败,退出码 2:没有这个目录,已展开")
        let ok = ActivityText(step: Step(tool: "click", note: "", callID: nil, detail: "", state: .ok))
        #expect(ok.spoken(expanded: nil) == "点击,成功")
        #expect(ToolGroup.spoken("已查阅 3 项", closed: true, open: false) == "已查阅 3 项,已结束,已收起")
        #expect(ToolGroup.spoken("终端 列出桌面", closed: false, open: true) == "终端 列出桌面,进行中,已展开")
    }

    @Test("主 Agent 的工具行同一套:动作名不露内部名,没成的带原因")
    func toolRow() throws {
        let kind = ChatFeed.Kind.tool(callID: "c", name: "mcp__pulse__create_note", summary: "周报", status: .failed("没有写权限"))
        let text = try #require(ActivityText(tool: kind))
        #expect(text.action == "调用工具" && text.detail == "周报" && text.state == .failed && text.reason == "没有写权限")
        #expect(ActivityText(tool: .notice("x")) == nil)
    }

    @Test("步骤行、工具组头、收起的卡:点得到的高度不小于 20pt")
    func hitHeights() {
        let step = Step(tool: "look", note: "", callID: "c", detail: "标题", state: .ok)
        #expect(height(ActivityLine(text: ActivityText(step: step))) >= ActivityMetrics.minHitHeight)
        let messages = [1, 2].map { ChatFeed.Message(id: $0, kind: .tool(callID: "c", name: "look", summary: "", status: .ok("")), mark: nil) }
        #expect(height(ToolGroup(messages: messages, categories: [.other, .other], closed: true, open: false) {}) >= ActivityMetrics.minHitHeight)
        #expect(ActivityMetrics.minHitHeight >= 20)
    }

    @Test("收起的卡:任务在跑多一行当前这一步,结束后不留;读屏也念得到")
    func collapsedCardShowsCurrentStep() {
        func card(_ stage: ChatFeed.TaskEntry.Stage, _ steps: [Step]) -> TaskCardRow {
            TaskCardRow(taskID: "t", entry: .init(taskID: "t", kind: "desktop", instruction: "清理桌面", stage: stage, steps: steps), actions: .inert)
        }
        let step = Step(tool: "run_script", note: "", callID: "c", detail: "列出桌面", state: .running)
        let bare = height(card(.running, []))
        #expect(height(card(.running, [step])) > bare + 8)
        #expect(height(card(.completed, [step])) == height(card(.completed, [])))
        #expect(card(.running, [step]).spokenSummary == "任务,清理桌面,进行中,当前:终端 列出桌面,已收起")
        #expect(card(.completed, [step]).spokenSummary == "任务,清理桌面,完成,已收起")
    }
}
