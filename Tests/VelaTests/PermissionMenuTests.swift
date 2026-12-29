import AgentCore
import AppKit
import SwiftUI
import Testing
@testable import Session
@testable import Vela

/// 输入卡片底排的下拉单(权限档 ADR-0025、模型与强度):接管哪些键、按键怎么动开合与高亮、三档是不是各占一行。
/// 真实按键到不了测试里(事件监视器只在应用正式跑起来时才被调),这里只测它拿到键之后要做的事
@MainActor
@Suite("底排下拉单", .windowTurn, .timeLimit(.minutes(3)))
struct PermissionMenuTests {
    private func key(_ keyCode: UInt16) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                         characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: keyCode)!
    }

    @Test("接管的键:Esc 收起、上下键移动高亮、回车与小键盘回车选中")
    func handledKeys() {
        #expect(SelectorMenuKeys.action(for: key(53)) == .close)
        #expect(SelectorMenuKeys.action(for: key(125)) == .down)
        #expect(SelectorMenuKeys.action(for: key(126)) == .up)
        #expect(SelectorMenuKeys.action(for: key(36)) == .confirm)
        #expect(SelectorMenuKeys.action(for: key(76)) == .confirm)
    }

    @Test("上下键绕着各行转高亮;Esc 只收起、不选")
    func arrowsWrapHighlight() {
        var state = SelectorMenuState(open: .permission)
        #expect(state.apply(.down, count: 3) == nil)
        #expect(state.highlighted == 1)
        _ = state.apply(.down, count: 3)
        _ = state.apply(.down, count: 3)
        #expect(state.highlighted == 0) // 到底再往下,绕回第一行
        _ = state.apply(.up, count: 3)
        #expect(state.highlighted == 2) // 到顶再往上,绕到最后一行
        #expect(state.apply(.close, count: 3) == nil)
        #expect(state.open == nil)
    }

    @Test("回车选中高亮的那一行并收起;开着时行变少了,高亮不越界")
    func confirmPicksHighlighted() {
        var state = SelectorMenuState(open: .model, highlighted: 4)
        #expect(state.apply(.confirm, count: 6) == 4)
        #expect(state.open == nil)
        state = SelectorMenuState(open: .model, highlighted: 4)
        #expect(state.apply(.confirm, count: 2) == nil)
        #expect(state.open == nil)
        #expect(state.apply(.down, count: 0) == nil)
    }

    @Test("别的键不接管,照常发给输入框:字母、退格、Tab、空格、前删、左右箭头")
    func otherKeysPassThrough() {
        for keyCode: UInt16 in [0, 51, 48, 49, 117, 123, 124] {
            #expect(SelectorMenuKeys.action(for: key(keyCode)) == nil, "键码 \(keyCode)")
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
