import AppKit
import SwiftUI
import Testing
import TestWaits
@testable import Session
@testable import Vela

/// 「设置…」的快捷键(2026-12-23 用户报:对话窗口在前台时按 Cmd+逗号 没反应)。应用主菜单与菜单栏图标的下拉菜单用同一个
/// `SettingsMenuButton`,点它或按快捷键都走对话窗口 /settings 用的那个打开器。
/// 主菜单是测试自己拼的:应用里由 main.swift 的 `.commands { MainMenuCommands(…) }` 装上,那一行在单元测试里装不起来,靠评审看
@MainActor
@Suite("设置的快捷键", .serialized, .windowTurn, .timeLimit(.minutes(3)))
struct SettingsShortcutTests {
    /// 按一下 Cmd+逗号
    private func commandComma(in window: NSWindow? = nil) throws -> NSEvent {
        try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
                                      windowNumber: window?.windowNumber ?? 0, context: nil, characters: ",",
                                      charactersIgnoringModifiers: ",", isARepeat: false, keyCode: 43))
    }

    /// 装着「设置…」的一份主菜单;`body` 期间打开器记下每次要开的分页,用完还原
    private func withMainMenu(_ body: @MainActor (_ opened: @MainActor () -> [SettingsPage?]) async throws -> Void) async throws {
        _ = NSApplication.shared
        let previous = NSApp.mainMenu
        defer { NSApp.mainMenu = previous }
        var pages: [SettingsPage?] = []
        AppEnvironment.settingsOpener.register { pages.append($0) }
        defer { AppEnvironment.settingsOpener.register { _ in } }
        let main = NSMenu()
        let app = NSMenuItem(title: "Vela", action: nil, keyEquivalent: "")
        app.submenu = NSHostingMenu(rootView: SettingsMenuButton())
        main.addItem(app)
        NSApp.mainMenu = main
        app.submenu?.update()
        try await body { pages }
    }

    @Test("「设置…」装进主菜单后:Cmd+逗号 触发它,打开器收到「回到上次的分页」")
    func shortcutOpensSettings() async throws {
        try await withMainMenu { opened in
            let item = try #require(NSApp.mainMenu?.items.first?.submenu?.items.first)
            #expect(item.title == "设置…")
            #expect(item.keyEquivalent == ",")
            #expect(item.keyEquivalentModifierMask == .command)
            #expect(NSApp.mainMenu?.performKeyEquivalent(with: try commandComma()) == true)
            #expect(opened() == [nil])
        }
    }

    @Test("输入框有焦点、命令弹窗开着:Cmd+逗号 照样打开设置,字里不多出逗号")
    func inputDoesNotSwallowShortcut() async throws {
        try await withMainMenu { opened in
            try await ChatWindowFixture.withWindow(feed: ChatFeed(), size: NSSize(width: 440, height: 580)) { controller, window in
                let input = try #require(ChatWindowFixture.scrollViews(in: window).lazy.compactMap { $0.view.documentView as? NSTextView }.first)
                #expect(window.makeFirstResponder(input))
                input.insertText("/", replacementRange: NSRange(location: NSNotFound, length: 0))
                #expect(controller.composerMenu.state.isOpen)
                // 与系统派发同一条路:先问窗口里的视图,没人接再问主菜单
                NSApp.sendEvent(try commandComma(in: window))
                #expect(opened() == [nil])
                #expect(input.string == "/")
                #expect(window.firstResponder === input)
                controller.composerMenu.close()
            }
        }
    }
}
