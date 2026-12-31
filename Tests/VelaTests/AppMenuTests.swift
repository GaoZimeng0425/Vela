import AppKit
import KeyboardShortcuts
import SwiftUI
import Testing
import TestTempRoot
import TestWaits
@testable import HotkeyCenter
@testable import Session
@testable import Vela

/// 菜单栏图标的下拉菜单与应用主菜单共用的几项。菜单是测试自己拼的:应用里由 main.swift 的 `.commands` 装上,
/// 那一行在单元测试里装不起来,靠评审看。主 Agent 忙时「重新开始对话」变灰在 AgentCommandsTests(要一个真的主 Agent)
@MainActor
@Suite("应用菜单 AppMenu", .serialized, .windowTurn, .timeLimit(.minutes(5)))
struct AppMenuTests {
    private func menu(_ content: some View) -> NSMenu {
        _ = NSApplication.shared
        let menu = NSHostingMenu(rootView: content)
        menu.update()
        return menu
    }

    @Test("「对话窗口」的热键显示在键位列,标题里不拼;换了键跟着变,清掉就没有")
    func chatHotkeyInKeyColumn() async throws {
        defer { KeyboardShortcuts.setShortcut(nil, for: .velaChatWindow) }
        KeyboardShortcuts.setShortcut(.init(.v, modifiers: [.control, .option]), for: .velaChatWindow)
        let menu = menu(ChatWindowMenuButton {})
        @MainActor func shows(_ key: String, _ modifiers: NSEvent.ModifierFlags) async -> Bool {
            await TestWaits.untilOnMain(within: ChatWindowApprovalProbe.patience) {
                menu.update()
                guard let item = menu.items.first else { return false }
                return item.title == "对话窗口" && item.keyEquivalent.lowercased() == key && (key.isEmpty || item.keyEquivalentModifierMask == modifiers)
            }
        }
        #expect(await shows("v", [.control, .option]))
        KeyboardShortcuts.setShortcut(.init(.j, modifiers: [.command, .option]), for: .velaChatWindow)
        #expect(await shows("j", [.command, .option]))
        KeyboardShortcuts.setShortcut(nil, for: .velaChatWindow)
        #expect(await shows("", []))
    }

    @Test("Cmd+W 关掉对话窗口:录音作废,在跑的任务不停")
    func commandWClosesChat() async throws {
        let previous = NSApplication.shared.mainMenu
        defer { NSApp.mainMenu = previous }
        let feed = ChatFeed()
        feed.updateTask(.init(taskID: "t1", kind: "desktop", instruction: "归档截图", stage: .running))
        var stopped: [String] = []
        let voice = ChatWindowFixture.makeVoice()
        let actions = ChatTaskActions(approvals: nil, stop: { stopped.append($0) }, stepDetail: { _, _ in nil })
        try await ChatWindowFixture.withWindow(feed: feed, size: NSSize(width: 440, height: 580), voice: voice, taskActions: actions) { _, window in
            // 全透明地排在最后面:用户看不见;测试进程不在前台,「正在用的那扇」由测试给
            window.alphaValue = 0
            window.ignoresMouseEvents = true
            window.orderBack(nil)
            let file = NSMenuItem(title: "文件", action: nil, keyEquivalent: "")
            file.submenu = menu(CloseWindowMenuButton(front: { window }))
            let main = NSMenu()
            main.addItem(file)
            NSApp.mainMenu = main
            #expect(file.submenu?.items.first?.title == "关闭")
            voice.toggle()
            #expect(voice.phase == .recording && window.isVisible)

            let press = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
                                                      windowNumber: window.windowNumber, context: nil, characters: "w",
                                                      charactersIgnoringModifiers: "w", isARepeat: false, keyCode: 13))
            NSApp.sendEvent(press)
            #expect(!window.isVisible)
            #expect(await TestWaits.untilOnMain(within: ChatWindowApprovalProbe.patience) { voice.phase == .idle })
            #expect(stopped.isEmpty && feed.tasks["t1"]?.stage == .running)
        }
    }

    @Test("「任务面板」子菜单:开关打着勾、点一下就关;三种样式选哪个就换哪个")
    func taskPanelMenu() async throws {
        let suite = TestTempRoot.suiteName("appMenu")
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = TaskPanelSettings(defaults: defaults)
        let menu = menu(TaskPanelMenu(settings: settings))
        let submenu = try #require(menu.items.first?.submenu)
        submenu.update()
        #expect(menu.items.first?.title == "任务面板")
        @MainActor func choose(_ title: String) throws {
            let index = submenu.indexOfItem(withTitle: title)
            try #require(index >= 0, "\(submenu.items.map(\.title))")
            submenu.performActionForItem(at: index)
        }
        #expect(submenu.item(withTitle: "显示任务面板")?.state == .on)
        try choose("显示任务面板")
        #expect(!settings.isOpen)
        for style in TaskPanelStyle.allCases {
            try choose(style.title)
            #expect(settings.style == style)
        }
    }

    @Test("「待办面板」子菜单:开关与置顶都打着勾、点一下就换;默认关")
    func todoPanelMenu() async throws {
        let suite = TestTempRoot.suiteName("appMenu")
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = TodoPanelSettings(defaults: defaults)
        let panel = menu(TodoPanelMenu(settings: settings))
        let submenu = try #require(panel.items.first?.submenu)
        submenu.update()
        #expect(panel.items.first?.title == "待办面板")
        #expect(submenu.item(withTitle: "显示待办面板")?.state == .off) // 默认关(ADR-0056 第 3 条)
        @MainActor func choose(_ title: String, in target: NSMenu) throws {
            let index = target.indexOfItem(withTitle: title)
            try #require(index >= 0, "\(target.items.map(\.title))")
            target.performActionForItem(at: index)
        }
        try choose("显示待办面板", in: submenu)
        #expect(settings.isOpen)
        // 重拼一份子菜单看勾(全套跑时别的套件的窗口测试在主线程上交错,就地 update 不一定重画)
        let reloaded = try #require(menu(TodoPanelMenu(settings: settings)).items.first?.submenu)
        reloaded.update()
        #expect(reloaded.item(withTitle: "显示待办面板")?.state == NSControl.StateValue.on)
        try choose("置顶", in: reloaded)
        #expect(settings.isPinned)
        let pinned = try #require(menu(TodoPanelMenu(settings: settings)).items.first?.submenu)
        pinned.update()
        #expect(pinned.item(withTitle: "置顶")?.state == NSControl.StateValue.on)
    }

    @Test("待办面板热键的名字不与既有的冲突;录制校验认得出主热键与对话窗口热键")
    func todoPanelHotkeyDistinct() async throws {
        #expect(!HotkeyAction.allCases.map(\.registrationName).contains(.velaTodoPanel))
        #expect(KeyboardShortcuts.Name.velaChatWindow != .velaTodoPanel)
        // 冲突校验:主热键的现组合与对话窗口热键的组合都认得出(每次只留一个组合,免得撞上同名)
        defer {
            KeyboardShortcuts.setShortcut(nil, for: .velaDictation)
            KeyboardShortcuts.setShortcut(nil, for: .velaChatWindow)
        }
        let combo = KeyboardShortcuts.Shortcut(.k, modifiers: [.control, .option])
        KeyboardShortcuts.setShortcut(combo, for: .velaDictation)
        #expect(TodoPanelHotkey.conflictName(with: combo) == "按住听写")
        KeyboardShortcuts.setShortcut(nil, for: .velaDictation)
        KeyboardShortcuts.setShortcut(combo, for: .velaChatWindow)
        #expect(TodoPanelHotkey.conflictName(with: combo) == "对话窗口")
        KeyboardShortcuts.setShortcut(nil, for: .velaChatWindow)
        #expect(TodoPanelHotkey.conflictName(with: combo) == nil)
        #expect(TodoPanelHotkey.conflictName(with: KeyboardShortcuts.Shortcut(.m, modifiers: [.command])) == nil)
        // 反向(评审必须修 1):待办面板录了的组合,指点工具键也录不进(taken 认得出待办面板)
        KeyboardShortcuts.setShortcut(combo, for: .velaTodoPanel)
        #expect(PointingToolKeys.taken(by: combo, recording: .selector) == "待办面板")
        KeyboardShortcuts.setShortcut(nil, for: .velaTodoPanel)
        #expect(PointingToolKeys.taken(by: combo, recording: .selector) == nil)
    }

    @Test("默认的 ⌃⌥T 撞上用户早就录好的键:待办面板的默认让路;没撞的留着,用户自己录的不动")
    func todoPanelDefaultYieldsToRecordedKeys() throws {
        defer {
            KeyboardShortcuts.setShortcut(nil, for: .velaChatWindow)
            KeyboardShortcuts.setShortcut(nil, for: .velaTodoPanel)
        }
        KeyboardShortcuts.setShortcut(nil, for: .velaChatWindow)
        // 没撞:默认留着
        KeyboardShortcuts.setShortcut(TodoPanelHotkey.defaultShortcut, for: .velaTodoPanel)
        TodoPanelHotkey.yieldDefaultIfTaken()
        #expect(KeyboardShortcuts.getShortcut(for: .velaTodoPanel) == TodoPanelHotkey.defaultShortcut)
        // 升级前对话窗口键恰好录成了同一个组合:默认让路(清掉),对话窗口键不动
        KeyboardShortcuts.setShortcut(TodoPanelHotkey.defaultShortcut, for: .velaChatWindow)
        TodoPanelHotkey.yieldDefaultIfTaken()
        #expect(KeyboardShortcuts.getShortcut(for: .velaTodoPanel) == nil)
        #expect(KeyboardShortcuts.getShortcut(for: .velaChatWindow) == TodoPanelHotkey.defaultShortcut)
        KeyboardShortcuts.setShortcut(nil, for: .velaChatWindow)
    }
}
