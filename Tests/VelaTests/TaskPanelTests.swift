import AppKit
import Foundation
import SwiftUI
import Testing
import TestTempRoot
import TestWaits
@testable import Session
@testable import TaskBoard
@testable import Vela

/// 任务面板:三种样式怎么排、开关记档、窗口开关(窗口建出来只查状态)。
@MainActor
@Suite("任务面板", .windowTurn, .timeLimit(.minutes(5)))
struct TaskPanelTests {
    private func entry(_ id: String, _ stage: ChatFeed.TaskEntry.Stage, at: TimeInterval?, ended: TimeInterval? = nil)
        -> ChatFeed.TaskEntry {
        ChatFeed.TaskEntry(taskID: id, kind: "desktop", instruction: id, stage: stage, dispatchedAt: at, endedAt: ended)
    }

    private func withDefaults(_ body: (UserDefaults) throws -> Void) rethrows {
        let suite = TestTempRoot.suiteName("taskPanel")
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        try body(defaults)
    }

    @Test("列表:没结束的新的在上;已结束的按结束时刻新的在上,最多 30 张")
    func listOrder() {
        var tasks = [entry("a", .running, at: 1), entry("b", .awaitingApproval, at: 3), entry("c", .dispatched, at: 2),
                     entry("d", .completed, at: 1, ended: 5), entry("e", .failed, at: 2, ended: 9)]
        let groups = TaskPanelLayout.list(tasks)
        #expect(groups.active.map(\.taskID) == ["b", "c", "a"])
        #expect(groups.finished.map(\.taskID) == ["e", "d"])
        tasks = (0..<40).map { entry("f\($0)", .completed, at: 0, ended: Double($0)) }
        #expect(TaskPanelLayout.list(tasks).finished.count == 30)
        #expect(TaskPanelLayout.list(tasks).finished.first?.taskID == "f39")
    }

    @Test("已结束而名下还有没做完的,不受 30 张的上限:停止按钮在它卡上")
    func holdingCardsStay() {
        var tasks = (0..<40).map { entry("f\($0)", .completed, at: 0, ended: Double($0 + 10)) }
        var old = entry("old", .completed, at: 0, ended: 1)
        var middle = entry("middle", .completed, at: 0, ended: 2)
        var leaf = entry("leaf", .running, at: 1)
        middle.dispatchedBy = "old"
        leaf.dispatchedBy = "middle"
        tasks += [old, middle, leaf]
        let finished = TaskPanelLayout.list(tasks).finished.map(\.taskID)
        #expect(finished.count == 32 && finished.suffix(2) == ["middle", "old"])
        old.dispatchedBy = "leaf" // 记号成环也走得完
        #expect(TaskPanelLayout.list([old, middle, leaf]).finished.count == 2)
    }

    @Test("分列:看板六列依次排开,每张卡在自己那一列")
    func columns() {
        let columns = TaskPanelLayout.columns([entry("a", .running, at: 1), entry("b", .stopped, at: 2, ended: 3)])
        #expect(columns.map(\.stage) == [.dispatched, .running, .awaitingApproval, .completed, .failed, .stopped])
        #expect(columns[1].tasks.map(\.taskID) == ["a"])
        #expect(columns[5].tasks.map(\.taskID) == ["b"])
    }

    @Test("浮窗:没结束的开;开着的结束了留着;用户关掉的不再开;不在看板上的不开")
    func floatingIDs() {
        let tasks = [entry("a", .running, at: 1), entry("b", .completed, at: 1, ended: 2), entry("c", .completed, at: 1, ended: 2),
                     entry("d", .running, at: 1)]
        let ids = TaskPanelLayout.floatingIDs(tasks, open: ["b", "zz"], dismissed: ["d"])
        #expect(ids == ["a", "b"])
    }

    @Test("开关、样式、置顶记在设置里,重开照旧")
    func settingsPersist() {
        withDefaults { defaults in
            let settings = TaskPanelSettings(defaults: defaults)
            settings.setOpen(true)
            settings.setStyle(.columns)
            settings.togglePin()
            let again = TaskPanelSettings(defaults: defaults)
            #expect(again.isOpen && again.style == .columns && again.isPinned)
        }
    }

    @Test("没存过设置:默认开着、浮窗;关掉就记住,重启仍是关的,再打开还是浮窗")
    func defaultsToOpenFloating() {
        withDefaults { defaults in
            let fresh = TaskPanelSettings(defaults: defaults)
            #expect(fresh.isOpen && fresh.style == .floating && !fresh.isPinned)
            fresh.setOpen(false)
            let again = TaskPanelSettings(defaults: defaults)
            #expect(!again.isOpen && again.style == .floating)
        }
    }

    @Test("存过的照旧听用户的:存过关的不自己打开;以前只存过开关、没选过样式的仍是列表")
    func savedChoicesWin() {
        withDefaults { defaults in
            defaults.set(true, forKey: TaskPanelSettings.openKey)
            #expect(TaskPanelSettings(defaults: defaults).style == .list)
            defaults.set(false, forKey: TaskPanelSettings.openKey)
            #expect(!TaskPanelSettings(defaults: defaults).isOpen)
        }
        withDefaults { defaults in
            defaults.set("columns", forKey: TaskPanelSettings.styleKey)
            #expect(TaskPanelSettings(defaults: defaults).style == .columns)
        }
    }

    @Test("没存过设置时派出两件:自动出两扇小窗,标题是各自说明的第一句;关掉一扇不影响另一扇,也不停任务;菜单里关掉后重启仍是关的")
    func twoTasksOpenTwoWindows() {
        _ = NSApplication.shared
        withDefaults { defaults in
            let feed = ChatFeed()
            var stopped: [String] = []
            let actions = ChatTaskActions(approvals: nil, stop: { stopped.append($0) }, stepDetail: { _, _ in nil })
            let panel = TaskPanelController(feed: feed, actions: actions, defaults: defaults)
            panel.apply()
            #expect(panel.openFloatingIDs.isEmpty && !panel.isMainVisible) // 没有任务不出窗
            var first = entry("a", .running, at: 1), second = entry("b", .dispatched, at: 2)
            first.instruction = "把下载目录里的截图归档。重名的先别动"
            second.instruction = "查网站通不通"
            feed.updateTask(first)
            feed.updateTask(second)
            panel.apply()
            #expect(panel.openFloatingIDs == ["a", "b"])
            #expect(panel.floatingTitle("a") == "把下载目录里的截图归档" && panel.floatingTitle("b") == "查网站通不通")
            panel.closeFloatingByUser("a")
            #expect(panel.openFloatingIDs == ["b"] && stopped.isEmpty && panel.settings.isOpen)
            panel.settings.setOpen(false)
            let relaunched = TaskPanelController(feed: feed, actions: actions, defaults: defaults)
            relaunched.apply()
            #expect(relaunched.openFloatingIDs.isEmpty && !relaunched.settings.isOpen)
        }
    }

    @Test("启动:早已结束的、上次没做完被补发失败的旧任务都不开窗;之后新派的才开")
    func startupOpensNothingForOldTasks() async throws {
        _ = NSApplication.shared
        let suite = TestTempRoot.suiteName("taskPanel")
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var script = PhoneTaskSourceTests.TaskScript()
        script.dispatch("old", instruction: "早就做完了")
        script.completed("old", conclusion: "好")
        script.dispatch("crashed", instruction: "上次没做完")
        script.progress("crashed", "start")
        script.failed("crashed", reason: "processRestart", from: "app")
        let board = TaskLedger(appSource: "app")
        #expect(board.replay(script.events).isEmpty)
        let feed = ChatFeed()
        let panel = TaskPanelController(feed: feed, actions: .inert, defaults: defaults)
        panel.apply()
        let signal = ChangeSignal()
        signal.watch(feed.objectWillChange)
        let bridge = TaskFeedBridge(feed: feed)
        bridge.start(board: board)
        defer { bridge.stop(); panel.settings.setOpen(false) }
        script.dispatch("new", instruction: "新派的")
        try board.apply(try #require(script.events.last))
        try await signal.until { feed.tasks["new"] != nil }
        panel.apply()
        #expect(panel.openFloatingIDs == ["new"])
    }

    @Test("浮窗停在最新一步:步骤多得一屏放不下时,新来的一步露在底下")
    func floatingFollowsLatestStep() async throws {
        _ = NSApplication.shared
        let feed = ChatFeed()
        func update(steps: Int) {
            var task = entry("a", .running, at: 1)
            task.steps = (1...steps).map { .init(tool: "look", note: "", callID: "c\($0)", detail: "第 \($0) 步", state: .ok) }
            feed.updateTask(task)
        }
        update(steps: 3)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: TaskPanelController.floatingSize), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = NSHostingView(rootView: TaskFloatingPanel(feed: feed, taskID: "a", actions: .inert))
        window.contentView?.layoutSubtreeIfNeeded()
        let list = try #require(ChatWindowFixture.scrollViews(in: window).first?.view)
        for steps in [20, 40] {
            update(steps: steps)
            #expect(await TestWaits.untilOnMain {
                window.contentView?.layoutSubtreeIfNeeded()
                let height = list.documentView?.frame.height ?? 0
                return height > CGFloat(TaskStepFold.limit) * ActivityMetrics.minHitHeight && list.contentView.bounds.maxY >= height - 2
            }, "\(steps) 步")
        }
    }

    @Test("标题取任务说明的第一句;说明是空的用类型", arguments: [
        ("查一下天气。然后告诉我", "查一下天气"), ("第一行\n第二行", "第一行"), ("Open Notes. Then type", "Open Notes"),
        ("跑 a.sh 再看结果", "跑 a.sh 再看结果"), ("  要不要紧?看看 ", "要不要紧?"), ("快\u{FF01}再来", "快\u{FF01}"), ("", "desktop"),
        ("打开 https://a.test/?q=1 看看", "打开 https://a.test/?q=1 看看"), ("1. 打开备忘录", "1. 打开备忘录"),
    ])
    func titles(instruction: String, title: String) {
        #expect(TaskPanelLayout.title(.init(taskID: "t", kind: "desktop", instruction: instruction, stage: .running)) == title)
    }

    @Test("窗口:列表开一扇,用户关掉 = 面板关了;浮窗每件没结束的任务一扇,用户关掉的不再开;置顶改层级")
    func windows() {
        _ = NSApplication.shared
        withDefaults { defaults in
            let feed = ChatFeed()
            feed.updateTask(entry("a", .running, at: 1))
            feed.updateTask(entry("b", .completed, at: 1, ended: 2))
            defaults.set(false, forKey: TaskPanelSettings.openKey)
            defaults.set("list", forKey: TaskPanelSettings.styleKey)
            let panel = TaskPanelController(feed: feed, actions: .inert, defaults: defaults)
            panel.apply()
            #expect(!panel.isMainVisible)

            panel.settings.setOpen(true)
            #expect(panel.isMainVisible)
            // 标题栏藏着,名字给读屏:念得出是哪一扇
            #expect(panel.listWindow?.accessibilityTitle() == "任务面板 · 列表" && panel.listWindow?.titleVisibility == .hidden)
            panel.closeMainByUser()
            #expect(!panel.settings.isOpen && !panel.isMainVisible)

            panel.settings.setStyle(.floating)
            panel.settings.setOpen(true)
            #expect(panel.openFloatingIDs == ["a"])
            panel.closeFloatingByUser("a")
            #expect(panel.openFloatingIDs.isEmpty)
            panel.apply()
            #expect(panel.openFloatingIDs.isEmpty)

            panel.settings.setOpen(false)
            #expect(panel.openFloatingIDs.isEmpty && !panel.isMainVisible)
        }
    }

    @Test("自己关窗不当成用户关:列表换分列只剩一扇、面板仍开;浮窗换列表再换回,浮窗照开;任务结束浮窗留着")
    func internalCloses() {
        _ = NSApplication.shared
        withDefaults { defaults in
            let feed = ChatFeed()
            feed.updateTask(entry("a", .running, at: 1))
            let before = Set(NSApp.windows.map(ObjectIdentifier.init)) // 并行的测试也开着窗,只数这里新开的
            let panel = TaskPanelController(feed: feed, actions: .inert, defaults: defaults)
            panel.settings.setStyle(.columns)
            panel.apply()
            #expect(panel.settings.isOpen && panel.isMainVisible)
            let opened = NSApp.windows.filter { $0 is TaskPanelWindow && $0.isVisible && !before.contains(ObjectIdentifier($0)) }
            #expect(opened.map(\.title) == ["任务面板 · 分列"])

            panel.settings.setStyle(.floating)
            #expect(!panel.isMainVisible && panel.openFloatingIDs == ["a"])
            panel.settings.setStyle(.list)
            panel.settings.setStyle(.floating)
            #expect(panel.openFloatingIDs == ["a"])

            feed.updateTask(entry("a", .completed, at: 1, ended: 2))
            panel.apply()
            #expect(panel.openFloatingIDs == ["a"])

            // 用户关掉一扇还在跑的,再重新打开开关:再给看一遍
            feed.updateTask(entry("b", .running, at: 3))
            panel.apply()
            panel.closeFloatingByUser("b")
            #expect(!panel.openFloatingIDs.contains("b"))
            panel.apply()
            #expect(!panel.openFloatingIDs.contains("b"))
            panel.settings.setOpen(false)
            panel.settings.setOpen(true)
            #expect(panel.openFloatingIDs.contains("b"))
            panel.settings.setOpen(false)
        }
    }

    @Test("面板窗口不成为 key / main(干活 Agent 的按键不会落进来),第一下点击不被吞")
    func neverKey() {
        _ = NSApplication.shared
        let window = TaskPanelWindow(contentRect: .zero, styleMask: [.nonactivatingPanel], backing: .buffered, defer: true)
        #expect(!window.canBecomeKey && !window.canBecomeMain)
        #expect(FirstClickHostingView(rootView: EmptyView()).acceptsFirstMouse(for: nil))
    }

    @Test("置顶:面板窗口提到对话窗口同一层级")
    func pinLevel() {
        _ = NSApplication.shared
        withDefaults { defaults in
            let panel = TaskPanelController(feed: ChatFeed(), actions: .inert, defaults: defaults)
            panel.settings.setStyle(.list)
            #expect(panel.mainLevel == .normal)
            panel.settings.togglePin()
            #expect(panel.mainLevel == ChatWindowController.pinnedLevel)
            panel.settings.setOpen(false)
        }
    }
}
