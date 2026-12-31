import AppKit
import SwiftUI
import Testing
import TestTempRoot
import TestWaits
@testable import Vela

/// 对话输入框里的 Tab:命令弹窗没开时移到前后控件,弹窗开着时照旧归弹窗
@MainActor
@Suite("输入框的 Tab", .serialized, .windowTurn, .timeLimit(.minutes(5)))
struct ChatInputTabTests {
    private final class Draft: ObservableObject { @Published var text = "" }

    /// 停得住焦点的最小视图:系统没开「键盘导航」时 Tab 也停在它上面,结果不随机器的设置变
    private final class StopView: NSView {
        var name = ""
        override var acceptsFirstResponder: Bool { true }
    }

    private struct Stop: NSViewRepresentable {
        let name: String
        func makeNSView(context: Context) -> StopView { StopView() }
        func updateNSView(_ view: StopView, context: Context) { view.name = name }
    }

    /// 输入框前后各一个停得住焦点的视图
    private struct Form: View {
        @ObservedObject var draft: Draft
        let menu: ComposerMenuModel
        @State private var height: CGFloat = 26

        var body: some View {
            VStack {
                Stop(name: "前一个").frame(height: 20)
                ChatInputField(text: $draft.text, focusToken: 0, onSubmit: {}, height: $height, menu: menu).frame(height: height)
                Stop(name: "后一个").frame(height: 20)
            }
            .padding()
        }
    }

    /// 焦点停在前后哪一个视图上;在别处是空的
    private func focus(in window: NSWindow) -> String? { (window.firstResponder as? StopView)?.name }

    private func press(shift: Bool, in window: NSWindow) {
        let characters = shift ? "\u{19}" : "\t"
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            guard let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: shift ? .shift : [],
                                               timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                                               characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: 48) else { continue }
            window.sendEvent(event)
        }
    }

    private func withForm(_ body: @MainActor (Draft, ComposerMenuModel, NSWindow, NSTextView) async throws -> Void) async throws {
        _ = NSApplication.shared
        let suite = TestTempRoot.suiteName("inputTab")
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let menu = ComposerMenuModel(defaults: defaults, loadSkills: { .init(skills: []) }, yieldEscape: { _ in }, announce: { _ in })
        let draft = Draft()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 160), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: Form(draft: draft, menu: menu))
        defer { window.close() }
        window.contentView?.layoutSubtreeIfNeeded()
        let input = try #require(ChatWindowFixture.scrollViews(in: window).lazy.compactMap { $0.view.documentView as? NSTextView }.first)
        try await body(draft, menu, window, input)
    }

    @Test("弹窗没开:Tab 移到后一个控件,⇧Tab 移到前一个,草稿里不多出制表符", arguments: [(false, "后一个"), (true, "前一个")])
    func movesFocus(shift: Bool, target: String) async throws {
        try await withForm { draft, menu, window, input in
            window.makeFirstResponder(input)
            input.insertText("周报先别发", replacementRange: NSRange(location: NSNotFound, length: 0))
            #expect(!menu.state.isOpen && draft.text == "周报先别发")
            press(shift: shift, in: window)
            #expect(await TestWaits.untilOnMain { focus(in: window) == target }, "焦点在「\(focus(in: window) ?? "没有")」")
            #expect(draft.text == "周报先别发" && input.string == "周报先别发")
        }
    }

    /// 按钮收不收焦点跟着系统的「键盘导航」走,没开的机器上只有文字框停得住,这条不跑。
    /// 条件要写明在主线程上算:`.enabled(if:)` 是在后台线程上算的,`NSApplication` 头一次在那里建起来,系统就把那条线程记成主线程,
    /// 之后输入框带出系统的小浮层时,整个测试进程会不定时地崩(already on an AppKit thread,2026-12-31 查明)
    @Test("真的对话窗口:Tab 离开输入框到后面的按钮,⇧Tab 回得来,草稿不变",
          .enabled { @MainActor in NSApplication.shared.isFullKeyboardAccessEnabled })
    func realWindow() async throws {
        try await ChatWindowApprovalProbe.run { probe in
            await probe.settles { probe.inputView != nil }
            let input = try #require(probe.inputView)
            probe.window.makeFirstResponder(input)
            input.insertText("周报先别发", replacementRange: NSRange(location: NSNotFound, length: 0))
            await probe.settles { probe.item("发送")?.isEnabled == true }
            press(shift: false, in: probe.window)
            #expect(await probe.settles { probe.window.firstResponder !== input })
            press(shift: true, in: probe.window)
            #expect(await probe.settles { probe.window.firstResponder === input })
            #expect(input.string == "周报先别发")
        }
    }

    @Test("弹窗开着:Tab 照旧选中高亮的那条,⇧Tab 不移走焦点", arguments: [false, true])
    func popupKeepsTab(shift: Bool) async throws {
        try await withForm { _, menu, window, input in
            window.makeFirstResponder(input)
            input.insertText("/sto", replacementRange: NSRange(location: NSNotFound, length: 0))
            #expect(menu.state.isOpen && menu.state.selected?.title == "/stop")
            press(shift: shift, in: window)
            #expect(window.firstResponder === input)
            #expect(menu.state.isOpen == shift && input.string == (shift ? "/sto" : ""))
        }
    }
}
