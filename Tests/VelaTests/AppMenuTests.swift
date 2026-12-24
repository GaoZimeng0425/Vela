import AppKit
import KeyboardShortcuts
import SwiftUI
import Testing
import TestWaits
@testable import HotkeyCenter
@testable import Session
@testable import Vela

/// 菜单栏图标的下拉菜单与应用主菜单共用的几项。菜单是测试自己拼的:应用里由 main.swift 的 `.commands` 装上,
/// 那一行在单元测试里装不起来,靠评审看。主 Agent 忙时「重新开始对话」变灰在 AgentCommandsTests(要一个真的主 Agent)
@MainActor
@Suite("应用菜单 AppMenu", .serialized, .windowTurn, .timeLimit(.minutes(3)))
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
        let suite = "vela.tests.appMenu.\(UUID().uuidString)"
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
}
