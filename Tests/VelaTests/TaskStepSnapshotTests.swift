import AppKit
import Testing
import TestTempRoot
import TestWaits
@testable import Session
@testable import Vela

/// 步骤行、工具组、任务小窗上屏留影(见 WindowSnapshot;给了 VELA_CHAT_SHOTS 才跑)
@MainActor
@Suite("步骤与小窗上屏留影", .enabled(if: WindowSnapshot.directory != nil), .serialized, .windowTurn, .timeLimit(.minutes(5)))
struct TaskStepSnapshotTests {
    typealias Step = ChatFeed.TaskEntry.Step

    /// 任务卡在跑:收着、展开、点开一步;结束了的:收着、展开;只有脚本的旧任务;主 Agent 自己的工具组没闭合、闭合了、点开了
    enum Scene: String, CaseIterable {
        case cardsCollapsed, cardExpanded, stepOpened, finishedCollapsed, finishedExpanded, scriptsOnly, groupOpen, groupClosed, groupExpanded
    }

    static let steps = [
        Step(tool: "run_script", note: "退出码 0", callID: "c1", detail: "看看桌面上有哪些截图", state: .ok),
        Step(tool: "run_script", note: "无结果", callID: "c2", detail: "找找有没有重名的", state: .ok),
        Step(tool: "run_script", note: "退出码 1:mv: 截图-3.png: Permission denied", callID: "c3", detail: "把截图按日期移进文件夹", state: .failed),
        Step(tool: "open_app", note: "未执行:一次只做一个动作", callID: "c5", detail: "预览", state: .failed),
        Step(tool: "run_script", note: "", callID: "c4", detail: "换个办法,先改权限再移一遍", state: .running),
    ]
    private static let scripts = ["ls -1 ~/Desktop | head -40", "rg -l 周报 ~/Documents --glob '*.md' --max-count 1", "mkdir -p ~/Desktop/2026-11"]
        .enumerated().map { Step(tool: "run_script", note: "退出码 0", callID: "s\($0.offset)", detail: $0.element, state: .ok) }

    static let tasks: [ChatFeed.TaskEntry] = [
        .init(taskID: "t1", kind: "desktop", instruction: "把下载目录里上个月的截图按日期分进文件夹。重名的先别动", stage: .running,
              worker: "desktop", steps: steps, journalID: "j1", dispatchedAt: 1),
        .init(taskID: "t2", kind: "desktop", instruction: "看看官网通不通", stage: .running, worker: "desktop", steps: [steps[0]], journalID: "j2",
              dispatchedAt: 2),
    ]
    private static let finished = ChatFeed.TaskEntry(taskID: "t3", kind: "desktop", instruction: "整理上个月的截图", stage: .completed, worker: "desktop",
                                                     steps: steps.dropLast(), conclusion: "截图按日期分好了,重名的没动。", journalID: "j3", dispatchedAt: 3)
    private static let old = ChatFeed.TaskEntry(taskID: "t4", kind: "desktop", instruction: "调研 DSH 是什么", stage: .completed, worker: "desktop",
                                                steps: scripts, journalID: "j4", dispatchedAt: 4)
    private static let calls: [ChatFeed.Kind] = [
        .user("把上周的结论记到笔记里", .text),
        .tool(callID: "a", name: MainAgentTools.searchToolName, summary: "上周会议的结论", status: .ok("3 条")),
        .tool(callID: "b", name: "mcp__pulse__create_note", summary: "周会结论", status: .failed("没有写权限")),
        .tool(callID: "c", name: MainAgentTools.memoryToolName, summary: "周会结论:先修稳定性,再加功能", status: .running),
    ]

    static let detail: @Sendable (String, String) async -> TaskStepRecord? = { _, _ in
        .init(said: "先看看桌面上有哪些截图,再决定怎么分。", input: "$ ls -1 ~/Desktop | grep 截图", output: "退出码 0\n截图-1.png\n截图-2.png\n截图-3.png")
    }

    @Test("对话窗口", arguments: [false, true], Scene.allCases)
    func shootChat(dark: Bool, scene: Scene) async throws {
        try await ChatWindowApprovalProbe.run(feed: Self.feed(scene), size: NSSize(width: 440, height: 460), stepDetail: Self.detail) { probe in
            probe.window.alphaValue = 1
            try await WindowSnapshot.shoot(probe.window, behind: dark ? "black" : "white", as: scene.rawValue, dark: dark) {
                try await Self.arrange(scene, probe)
            }
        }
    }

    static func feed(_ scene: Scene) -> ChatFeed {
        let feed = ChatFeed()
        (tasks + [finished, old]).forEach(feed.updateTask)
        let kinds: [ChatFeed.Kind] = switch scene {
        case .cardsCollapsed, .cardExpanded, .stepOpened: [.user("整理一下截图,顺便看看官网", .text), .task(taskID: "t1"), .task(taskID: "t2")]
        case .finishedCollapsed, .finishedExpanded: [.user("整理一下截图", .text), .task(taskID: "t3"), .assistant("分好了。")]
        case .scriptsOnly: [.user("查一下 DSH 是什么", .text), .task(taskID: "t4"), .assistant("查到了。")]
        case .groupOpen: calls
        case .groupClosed, .groupExpanded: calls + [.assistant("记到本地了,笔记应用那边没有写权限。")]
        }
        if [.cardsCollapsed, .cardExpanded, .stepOpened, .groupOpen, .groupClosed, .groupExpanded].contains(scene) { feed.turnBegan() }
        feed.messages = kinds.enumerated().map { .init(id: $0.offset + 1, kind: $0.element, mark: nil) }
        return feed
    }

    /// 点开要拍的那一处
    static func arrange(_ scene: Scene, _ probe: ChatWindowApprovalProbe) async throws {
        let running = "任务,\(tasks[0].instruction),进行中,当前:正在执行 换个办法,先改权限再移一遍,已收起"
        switch scene {
        case .cardsCollapsed, .finishedCollapsed, .groupOpen, .groupClosed: break
        case .cardExpanded: try await probe.clickWhenReady(running)
        case .stepOpened:
            try await probe.clickWhenReady(running)
            try await probe.clickWhenReady("已执行,看看桌面上有哪些截图,已收起")
            await probe.settles { probe.frame(containing: "grep 截图") != nil }
        case .finishedExpanded: try await probe.clickWhenReady("任务,整理上个月的截图,完成,已收起")
        case .scriptsOnly: try await probe.clickWhenReady("任务,调研 DSH 是什么,完成,已收起")
        case .groupExpanded: try await probe.clickWhenReady("已查阅 1 项,已记下 1 条,已调用工具 1 次,已结束,已收起")
        }
    }

    @Test("没存过设置时派出两件:两扇小窗;再换成列表、分列", arguments: ["white", "black"])
    func shootFloating(behind: String) async throws {
        _ = NSApplication.shared
        let suite = TestTempRoot.suiteName("stepShots")
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let feed = ChatFeed()
        Self.tasks.forEach(feed.updateTask)
        let panel = TaskPanelController(feed: feed, actions: ChatTaskActions(approvals: nil, stop: { _ in }, stepDetail: { _, _ in nil }), defaults: defaults)
        panel.apply()
        defer { panel.settings.setOpen(false) }
        #expect(panel.openFloatingIDs == ["t1", "t2"])
        for taskID in ["t1", "t2"] {
            let title = try #require(panel.floatingTitle(taskID))
            let window = try #require(NSApp.windows.first { $0 is TaskPanelWindow && $0.isVisible && $0.title == title })
            try await WindowSnapshot.shoot(window, behind: behind, as: "floating-\(taskID)") {}
        }
        for style in [TaskPanelStyle.list, .columns] {
            panel.settings.setStyle(style)
            try await WindowSnapshot.shoot(try #require(panel.listWindow), behind: behind, as: "panel-\(style.rawValue)") {}
        }
    }
}
