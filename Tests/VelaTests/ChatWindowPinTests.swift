import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Session
@testable import Vela

/// 对话窗口的置顶开关(ADR-0021 第 7 条):层级、桌面规则与设置里的记档。窗口建出来不上屏,只查属性。
@MainActor
@Suite("对话窗口置顶", .timeLimit(.minutes(1)))
struct ChatWindowPinTests {
    /// 一套只给这次测试用的设置,用完清掉
    private func withDefaults(_ body: (UserDefaults) throws -> Void) rethrows {
        let suite = "vela.tests.chatPin.\(UUID().uuidString)"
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
                                              pinDefaults: defaults) { _ in }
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
                                                  pinDefaults: defaults) { _ in }
            controller.pin.toggle()
            #expect(controller.makeWindow().level == ChatWindowController.pinnedLevel)
        }
    }

    @Test("建窗两次拿到的是同一扇窗口,不会多造出一扇")
    func makeWindowIsIdempotent() throws {
        try withDefaults { defaults in
            let controller = ChatWindowController(feed: ChatFeed(), voice: makeVoice(),
                                                  pinDefaults: defaults) { _ in }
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
                                onSend: { _ in }, onClose: {})
            let plain = size(view, width: 440).height
            pin.toggle()
            let pinned = size(view, width: 440).height
            #expect(plain > 100)
            #expect(abs(pinned - plain) < 0.5)
        }
    }
}
