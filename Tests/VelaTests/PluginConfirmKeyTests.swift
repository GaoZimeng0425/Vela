import AppKit
import SwiftUI
import Testing
import TestWaits
@testable import Vela

/// 「打开」不能被回车触发:弹出真的弹窗,往里送一下回车
@MainActor
@Suite("插件弹窗的确认键", .serialized, .windowTurn, .timeLimit(.minutes(1)))
struct PluginConfirmKeyTests {
    @MainActor
    private final class Presses { var count = 0 }

    private struct Host: View {
        let confirmsOnReturn: Bool
        var failure: String?
        let presses: Presses
        @State private var shown = true

        var body: some View {
            Color.clear.sheet(isPresented: $shown) {
                EditorFrame(title: "t", isSaving: false, problems: [], cancel: {}, save: { presses.count += 1 },
                            confirmTitle: "打开", confirmsOnReturn: confirmsOnReturn, failure: failure) { Text("x") }
                    .frame(width: 400, height: 300)
            }
        }
    }

    @Test(arguments: [true, false])
    func returnKey(confirmsOnReturn: Bool) async throws {
        try await pressReturn(confirmsOnReturn: confirmsOnReturn, failure: nil, expected: confirmsOnReturn ? 1 : 0)
    }

    @Test("上一次没做成,确认键还能再点")
    func failureDoesNotLockConfirm() async throws {
        try await pressReturn(confirmsOnReturn: true, failure: "没打开成", expected: 1)
    }

    @Test("要认可的时候命令排第一节:作者写的说明在它后面,挤不走它")
    func commandComesFirst() {
        #expect(PluginDialogSections.order(reviewing: true).first == .command)
        #expect(!PluginDialogSections.order(reviewing: false).contains(.command))
        // 平时点进来,动作权限不能排到看不见的地方
        #expect(PluginDialogSections.order(reviewing: false) == [.about, .parameter, .action, .agent, .instruction, .log])
        #expect(PluginDialogSections.commandTitle(1) == "会一直运行")
        #expect(PluginDialogSections.commandTitle(2) == "会一直运行(共 2 条命令)")
    }

    private func pressReturn(confirmsOnReturn: Bool, failure: String?, expected: Int) async throws {
        _ = NSApplication.shared
        let presses = Presses()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: Host(confirmsOnReturn: confirmsOnReturn, failure: failure,
                                                          presses: presses))
        window.alphaValue = 0
        window.orderBack(nil)
        defer { window.close() }
        #expect(await TestWaits.untilOnMain { window.attachedSheet != nil })
        let sheet = try #require(window.attachedSheet)
        try await Task.sleep(for: .seconds(1)) // 弹窗里的按钮挂好:外面没有信号可等
        let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                                  windowNumber: sheet.windowNumber, context: nil, characters: "\r",
                                                  charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        _ = sheet.performKeyEquivalent(with: event)
        try await Task.sleep(for: .milliseconds(300))
        #expect(presses.count == expected)
    }
}
