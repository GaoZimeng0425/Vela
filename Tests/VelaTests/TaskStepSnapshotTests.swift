import AppKit
import Testing
import TestWaits
@testable import Session
@testable import Vela

/// 步骤行、工具组、任务小窗上屏留影(见 WindowSnapshot;给了 VELA_CHAT_SHOTS 才跑)
@MainActor
@Suite("步骤与小窗上屏留影", .enabled(if: WindowSnapshot.directory != nil), .serialized, .timeLimit(.minutes(2)))
struct TaskStepSnapshotTests {
    typealias Step = ChatFeed.TaskEntry.Step

    /// 任务卡收起、展开(连同点开的一步);工具组没闭合、闭合了、点开了
    enum Scene: String, CaseIterable { case cardsCollapsed, cardExpanded, groupOpen, groupClosed, groupExpanded }

    static let steps = [
        Step(tool: "run_script", note: "", callID: "c1", detail: "ls ~/Desktop", state: .ok),
        Step(tool: "run_script", note: "", callID: "c2", detail: "看看官网通不通", state: .ok),
        Step(tool: "run_script", note: "退出码 1:mv: 截图-3.png: Permission denied", callID: "c3", detail: "把截图按日期移进文件夹", state: .failed),
        Step(tool: "type_text", note: "", callID: "c4", detail: "上个月的截图已按日期归档,重名的两张没动", state: .running),
    ]
    static let tasks: [ChatFeed.TaskEntry] = [
        .init(taskID: "t1", kind: "desktop", instruction: "把下载目录里上个月的截图按日期分进文件夹。重名的先别动", stage: .running,
              worker: "desktop", steps: steps, journalID: "j1", dispatchedAt: 1),
        .init(taskID: "t2", kind: "desktop", instruction: "看看官网通不通", stage: .running, worker: "desktop", steps: [steps[1]], journalID: "j2",
              dispatchedAt: 2),
    ]
    private static let calls: [ChatFeed.Kind] = [
        .user("把上周的结论记到笔记里", .text),
        .tool(callID: "a", name: MainAgentTools.searchToolName, summary: "上周会议的结论", status: .ok("3 条")),
        .tool(callID: "b", name: "mcp__pulse__create_note", summary: "周会结论", status: .failed("没有写权限")),
        .tool(callID: "c", name: MainAgentTools.saveToolName, summary: "周会结论:先修稳定性,再加功能", status: .running),
    ]

    static let detail: @Sendable (String, String) async -> String? = { _, _ in "$ ls ~/Desktop\n\n退出码 0\n周报\n截图-1.png\n截图-2.png" }

    @Test("对话窗口", arguments: ["white", "black"], Scene.allCases)
    func shootChat(behind: String, scene: Scene) async throws {
        try await ChatWindowApprovalProbe.run(feed: Self.feed(scene), size: NSSize(width: 440, height: 460), stepDetail: Self.detail) { probe in
            probe.window.alphaValue = 1
            try await WindowSnapshot.shoot(probe.window, behind: behind, as: scene.rawValue) { try await Self.arrange(scene, probe) }
        }
    }

    static func feed(_ scene: Scene) -> ChatFeed {
        let feed = ChatFeed()
        tasks.forEach(feed.updateTask)
        feed.turnBegan()
        let kinds: [ChatFeed.Kind] = switch scene {
        case .cardsCollapsed, .cardExpanded: [.user("整理一下截图,顺便看看官网", .text), .task(taskID: "t1"), .task(taskID: "t2")]
        case .groupOpen: calls
        case .groupClosed, .groupExpanded: calls + [.assistant("记到本地了,笔记应用那边没有写权限。")]
        }
        feed.messages = kinds.enumerated().map { .init(id: $0.offset + 1, kind: $0.element, mark: nil) }
        return feed
    }

    /// 点开要拍的那一处
    static func arrange(_ scene: Scene, _ probe: ChatWindowApprovalProbe) async throws {
        switch scene {
        case .cardsCollapsed, .groupOpen, .groupClosed: break
        case .cardExpanded:
            try await probe.clickWhenReady("任务,\(tasks[0].instruction),进行中,当前:打字 上个月的截图已按日期归档,重名的两张没动,已收起")
            try await probe.clickWhenReady("终端,ls ~/Desktop,成功,已收起")
        case .groupExpanded:
            try await probe.clickWhenReady("已查阅 1 项,已记下 1 条,已调用工具 1 次,已结束,已收起")
        }
    }

    @Test("没存过设置时派出两件:两扇小窗;再换成列表、分列", arguments: ["white", "black"])
    func shootFloating(behind: String) async throws {
        _ = NSApplication.shared
        let suite = "vela.tests.stepShots.\(UUID().uuidString)"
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
