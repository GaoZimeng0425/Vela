import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Session
@testable import Vela

/// 任务面板:三种样式怎么排、开关记档、窗口开关(窗口建出来只查状态)。
@MainActor
@Suite("任务面板", .timeLimit(.minutes(1)))
struct TaskPanelTests {
    private func entry(_ id: String, _ stage: ChatFeed.TaskEntry.Stage, at: TimeInterval?, ended: TimeInterval? = nil)
        -> ChatFeed.TaskEntry {
        ChatFeed.TaskEntry(taskID: id, kind: "desktop", instruction: id, stage: stage, dispatchedAt: at, endedAt: ended)
    }

    private func withDefaults(_ body: (UserDefaults) throws -> Void) rethrows {
        let suite = "vela.tests.taskPanel.\(UUID().uuidString)"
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
            #expect(!settings.isOpen && settings.style == .list && !settings.isPinned)
            settings.setOpen(true)
            settings.setStyle(.columns)
            settings.togglePin()
            let again = TaskPanelSettings(defaults: defaults)
            #expect(again.isOpen && again.style == .columns && again.isPinned)
        }
    }

    @Test("窗口:列表开一扇,用户关掉 = 面板关了;浮窗每件没结束的任务一扇,用户关掉的不再开;置顶改层级")
    func windows() {
        _ = NSApplication.shared
        withDefaults { defaults in
            let feed = ChatFeed()
            feed.updateTask(entry("a", .running, at: 1))
            feed.updateTask(entry("b", .completed, at: 1, ended: 2))
            let panel = TaskPanelController(feed: feed, actions: .inert, defaults: defaults)
            panel.apply()
            #expect(!panel.isMainVisible)

            panel.settings.setOpen(true)
            #expect(panel.isMainVisible)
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
            let panel = TaskPanelController(feed: feed, actions: .inert, defaults: defaults)
            panel.settings.setOpen(true)
            panel.settings.setStyle(.columns)
            #expect(panel.settings.isOpen && panel.isMainVisible)
            #expect(NSApp.windows.filter { $0 is TaskPanelWindow && $0.isVisible }.count == 1)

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
            panel.settings.setOpen(true)
            #expect(panel.mainLevel == .normal)
            panel.settings.togglePin()
            #expect(panel.mainLevel == ChatWindowController.pinnedLevel)
            panel.settings.setOpen(false)
        }
    }
}
