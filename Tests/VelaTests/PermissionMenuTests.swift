import AgentCore
import AppKit
import SwiftUI
import Testing
@testable import Session
@testable import Vela

/// 自绘的权限档下拉单(ADR-0025):接管哪些键、三档是不是各占一行
@MainActor
@Suite("权限档下拉单", .timeLimit(.minutes(1)))
struct PermissionMenuTests {
    private func key(_ keyCode: UInt16) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                         characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: keyCode)!
    }

    @Test("接管的键:Esc 收起、上下键移动高亮、回车与小键盘回车选中")
    func handledKeys() {
        #expect(PermissionMenuKeys.action(for: key(53)) == .close)
        #expect(PermissionMenuKeys.action(for: key(125)) == .down)
        #expect(PermissionMenuKeys.action(for: key(126)) == .up)
        #expect(PermissionMenuKeys.action(for: key(36)) == .confirm)
        #expect(PermissionMenuKeys.action(for: key(76)) == .confirm)
    }

    @Test("别的键不接管,照常发给输入框:字母、退格、Tab、空格、前删、左右箭头")
    func otherKeysPassThrough() {
        for keyCode: UInt16 in [0, 51, 48, 49, 117, 123, 124] {
            #expect(PermissionMenuKeys.action(for: key(keyCode)) == nil, "键码 \(keyCode)")
        }
    }

    @Test("下拉单里三档各占一行:高度够三行(每行名称加说明),宽度收在 296 时摆得下")
    func listHasOneRowPerMode() {
        _ = NSApplication.shared
        let options = PermissionOptions(state: PermissionState())
        let host = NSHostingView(rootView: PermissionMenuList(options: options, highlighted: .constant(0)) { _ in }
            .environment(\.colorScheme, .dark).frame(width: 296))
        host.layoutSubtreeIfNeeded()
        let size = host.fittingSize
        #expect(size.height > 3 * 44)
        #expect(size.width <= 296)
    }
}
