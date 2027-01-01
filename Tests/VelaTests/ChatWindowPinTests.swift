import AppKit
import Foundation
import SwiftUI
import Testing
import TestTempRoot
@testable import Session
@testable import Vela

/// 对话窗口的置顶开关(ADR-0021 第 7 条):层级、桌面规则与设置里的记档。窗口建出来不上屏,只查属性。
@MainActor
@Suite("对话窗口置顶", .windowTurn, .timeLimit(.minutes(5)))
struct ChatWindowPinTests {
    /// 一套只给这次测试用的设置,用完清掉
    private func withDefaults(_ body: (UserDefaults) throws -> Void) rethrows {
        let suite = TestTempRoot.suiteName("chatPin")
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        try body(defaults)
    }

    private func makeVoice() -> ChatVoiceInput {
        let coordinator = SessionCoordinator(dictation: AgentAssemblyTests.HoldingDictation(),
                                             agent: AgentAssemblyTests.HoldingDictation())
        return ChatVoiceInput(transcriber: AgentAssemblyTests.Transcriber(""), coordinator: coordinator,
                              onText: { _ in }, onError: { _ in })
    }

    /// 按设置里记的开关建一个窗口(不上屏)
    private func makeWindow(defaults: UserDefaults) -> (controller: ChatWindowController, window: NSWindow) {
        let controller = ChatWindowController(feed: ChatFeed(), voice: makeVoice(),
                                              pinDefaults: defaults) { _, _, _ in }
        return (controller, controller.makeWindow())
    }

    /// 真布局一遍,返回理想尺寸(按这个宽度摆)
    private func size<V: View>(_ view: V, width: CGFloat) -> CGSize {
        _ = NSApplication.shared
        let host = NSHostingView(rootView: view.environment(\.colorScheme, .dark).frame(width: width))
        host.layoutSubtreeIfNeeded()
        return host.fittingSize
    }

    @Test("没置顶:普通层级,只在自己的桌面上")
    func unpinnedWindowIsNormal() throws {
        try withDefaults { defaults in
            let window = makeWindow(defaults: defaults).window
            #expect(window.level == .normal)
            #expect(window.collectionBehavior.isEmpty)
        }
    }

    @Test("记着置顶:新建的窗口一出来就浮在普通窗口之上,所有桌面都跟着,全屏应用上也盖得住")
    func pinnedWindowFloats() throws {
        try withDefaults { defaults in
            defaults.set(true, forKey: ChatPinModel.key)
            let window = makeWindow(defaults: defaults).window
            #expect(window.level == ChatWindowController.pinnedLevel)
            #expect(window.collectionBehavior.contains(.canJoinAllSpaces))
            #expect(window.collectionBehavior.contains(.fullScreenAuxiliary))
        }
    }

    @Test("置顶层在状态浮窗下面(浮窗是浮窗级),又在普通窗口之上")
    func pinnedLevelSitsBelowStatusPanel() {
        let pinned = ChatWindowController.pinnedLevel.rawValue
        #expect(pinned > NSWindow.Level.normal.rawValue)
        #expect(pinned < NSWindow.Level.floating.rawValue)
    }

    @Test("置顶的对话窗口降一级:浮窗级减二,低于指点覆盖窗(浮窗级减一)——覆盖着指下层元素时点得到")
    func pinnedLevelSitsBelowPointingOverlay() {
        let pinned = ChatWindowController.pinnedLevel.rawValue
        #expect(pinned == NSWindow.Level.floating.rawValue - 2)
        #expect(pinned < NSWindow.Level.floating.rawValue - 1) // 指点覆盖窗的层级(PointingOverlay.makeWindow)
    }

    @Test("点置顶按钮:已经在用的窗口当场换层级,再点收回")
    func togglingRetargetsExistingWindow() throws {
        try withDefaults { defaults in
            let box = makeWindow(defaults: defaults)
            box.controller.pin.toggle()
            #expect(box.window.level == ChatWindowController.pinnedLevel)
            #expect(box.window.collectionBehavior.contains(.canJoinAllSpaces))
            box.controller.pin.toggle()
            #expect(box.window.level == .normal)
            #expect(box.window.collectionBehavior.isEmpty)
        }
    }

    @Test("窗口还没建时点了置顶:不崩,之后建的窗口照开关来")
    func togglingBeforeWindowExists() throws {
        try withDefaults { defaults in
            let controller = ChatWindowController(feed: ChatFeed(), voice: makeVoice(),
                                                  pinDefaults: defaults) { _, _, _ in }
            controller.pin.toggle()
            #expect(controller.makeWindow().level == ChatWindowController.pinnedLevel)
        }
    }

    @Test("建窗两次拿到的是同一扇窗口,不会多造出一扇")
    func makeWindowIsIdempotent() throws {
        try withDefaults { defaults in
            let controller = ChatWindowController(feed: ChatFeed(), voice: makeVoice(),
                                                  pinDefaults: defaults) { _, _, _ in }
            let first = controller.makeWindow()
            let second = controller.makeWindow()
            #expect(first === second)
        }
    }

    @Test("开关记在设置里:重启应用后照旧")
    func pinSurvivesRelaunch() throws {
        try withDefaults { defaults in
            let pin = ChatPinModel(defaults: defaults)
            #expect(!pin.isPinned)
            pin.toggle()
            #expect(defaults.bool(forKey: ChatPinModel.key))
            #expect(ChatPinModel(defaults: defaults).isPinned)
            pin.toggle()
            #expect(!ChatPinModel(defaults: defaults).isPinned)
        }
    }

    @Test("卡片右上角画得出置顶按钮;切换置顶不改变卡片高度")
    func pinButtonRendersWithoutLayoutJump() throws {
        try withDefaults { defaults in
            let pin = ChatPinModel(defaults: defaults)
            let view = ChatView(feed: ChatFeed(), input: ChatInputModel(), pin: pin, voice: makeVoice(),
                                onSend: { _, _, _ in })
            let plain = size(view, width: 440).height
            pin.toggle()
            let pinned = size(view, width: 440).height
            #expect(plain > 100)
            #expect(abs(pinned - plain) < 0.5)
        }
    }

    // MARK: - 与设置窗口的前后

    /// 对话窗口与一扇替身的设置窗口(标识同真的那扇),都全透明地上屏:前后次序只有上了屏才有,全透明用户看不见。
    /// 只调「提到最前」那一步,不激活应用,免得抢走用户的焦点
    private func withSettings(pinned: Bool, _ body: (_ chat: ChatWindowController, _ window: NSWindow, _ settings: NSWindow) throws -> Void) rethrows {
        _ = NSApplication.shared
        try withDefaults { defaults in
            defaults.set(pinned, forKey: ChatPinModel.key)
            let (chat, window) = makeWindow(defaults: defaults)
            let settings = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 200), styleMask: [.titled, .closable],
                                    backing: .buffered, defer: false)
            settings.identifier = NSUserInterfaceItemIdentifier(SettingsWindow.id)
            settings.isReleasedWhenClosed = false
            for each in [window, settings] {
                each.alphaValue = 0
                each.ignoresMouseEvents = true
            }
            defer {
                settings.close()
                window.close()
                UserDefaults.standard.removeObject(forKey: "NSWindow Frame VelaChatWindow") // 位置的自动保存名是写死的生产名
            }
            try body(chat, window, settings)
        }
    }

    /// 两扇里靠前的那扇
    private func front(of windows: NSWindow...) -> NSWindow? {
        NSApp.orderedWindows.first { windows.contains($0) }
    }

    @Test("切去别的应用:对话窗口收起,置顶着的留在屏上", arguments: [false, true])
    func leavingFrontClosesUnpinnedChat(pinned: Bool) {
        withSettings(pinned: pinned) { chat, window, _ in
            chat.raise()
            chat.leaveFront()
            #expect(window.isVisible == pinned)
        }
    }

    @Test("置顶的对话窗口开着时打开设置:设置在前,又在状态浮窗的层级之下;被对话窗口盖住了再打开,也提到前面")
    func settingsOpensAbovePinnedChat() {
        withSettings(pinned: true) { chat, window, settings in
            chat.raise()
            SettingsWindow.raise()
            #expect(front(of: window, settings) === settings)
            #expect(settings.level < .floating)
            chat.raise() // 点回对话窗口
            #expect(front(of: window, settings) === window)
            SettingsWindow.raise()
            #expect(front(of: window, settings) === settings)
        }
    }

    @Test("设置先开着、再叫出置顶的对话窗口:对话窗口在前,点一下设置就能换过来(同一层级)")
    func pinnedChatShownOverSettings() {
        withSettings(pinned: true) { chat, window, settings in
            SettingsWindow.raise()
            #expect(settings.level == .normal) // 对话窗口没开着:设置是普通窗口
            chat.raise()
            #expect(front(of: window, settings) === window)
            settings.orderFrontRegardless()
            #expect(front(of: window, settings) === settings)
        }
    }

    @Test("设置开着时取消置顶:两扇都回普通层级,刚点过的对话窗口在前;再打开设置,设置在前")
    func unpinningReturnsSettingsToNormal() {
        withSettings(pinned: true) { chat, window, settings in
            chat.raise()
            SettingsWindow.raise()
            chat.pin.toggle()
            #expect(window.level == .normal)
            #expect(settings.level == .normal)
            #expect(front(of: window, settings) === window)
            SettingsWindow.raise()
            #expect(front(of: window, settings) === settings)
        }
    }

    @Test("设置开着时重新置顶:设置跟着换层级,刚点过的对话窗口在前;再打开设置,设置在前")
    func repinningTakesSettingsAlong() {
        withSettings(pinned: false) { chat, window, settings in
            chat.raise()
            SettingsWindow.raise()
            chat.pin.toggle()
            #expect(settings.level == ChatWindowController.pinnedLevel)
            #expect(front(of: window, settings) === window)
            SettingsWindow.raise()
            #expect(front(of: window, settings) === settings)
        }
    }

    @Test("关掉置顶的对话窗口:设置回普通层级,不再盖着别的应用")
    func closingPinnedChatReleasesSettings() {
        withSettings(pinned: true) { chat, window, settings in
            chat.raise()
            SettingsWindow.raise()
            window.close()
            #expect(settings.level == .normal)
            #expect(settings.isVisible)
        }
    }
}
