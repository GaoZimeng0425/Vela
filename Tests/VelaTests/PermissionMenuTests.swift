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

    @Test("模型单子多管的键:Tab 留在搜索框里、左右键报上去;Esc、上下、回车照旧")
    func modelMenuKeys() {
        #expect(SelectorMenuKeys.action(for: key(48), modelMenu: true) == .stay)
        #expect(SelectorMenuKeys.action(for: key(123), modelMenu: true) == .left)
        #expect(SelectorMenuKeys.action(for: key(124), modelMenu: true) == .right)
        #expect(SelectorMenuKeys.action(for: key(53), modelMenu: true) == .close)
        #expect(SelectorMenuKeys.action(for: key(125), modelMenu: true) == .down)
        #expect(SelectorMenuKeys.action(for: key(36), modelMenu: true) == .confirm)
        #expect(SelectorMenuKeys.action(for: key(0), modelMenu: true) == nil) // 字母照常进搜索框
    }

    @Test("左右键与 Tab 只报上来,不动开合与高亮;连思考强度算一行时上下键走得到它、回车把它交出去")
    func lateralKeysOnlyReport() {
        var state = SelectorMenuState(open: .model, highlighted: 2)
        #expect(state.apply(.left, count: 5) == nil)
        #expect(state.apply(.right, count: 5) == nil)
        #expect(state.apply(.stay, count: 5) == nil)
        #expect(state.highlighted == 2 && state.open == .model)
        // 四个模型加思考强度 = 5 行:从最后一行往下绕回第一行;高亮停在思考强度(第 4 号)上回车交出 4
        _ = state.apply(.down, count: 5)
        _ = state.apply(.down, count: 5)
        #expect(state.highlighted == 4)
        #expect(state.apply(.confirm, count: 5) == 4)
        #expect(state.open == nil)
    }

    @Test("输入法在组字时看得出:有没上屏的文字就算,没有不算")
    func seesComposing() {
        withInputWindow { _, text in
            #expect(!SelectorMenuKeys.isComposing(text))
            text.setMarkedText("pin", selectedRange: NSRange(location: 3, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
            #expect(SelectorMenuKeys.isComposing(text))
            text.unmarkText()
            #expect(!SelectorMenuKeys.isComposing(text))
            #expect(!SelectorMenuKeys.isComposing(nil))
            #expect(!SelectorMenuKeys.isComposing(NSButton()))
        }
    }

    @Test("搜索框拿走焦点之前,记下焦点在不在输入框上:输入框是第一响应者才算")
    func noticesInputFocus() {
        withInputWindow { window, input in
            #expect(!SelectorMenuFocus.inputHasFocus(in: window))
            #expect(!SelectorMenuFocus.inputHasFocus(in: nil))
            _ = window.makeFirstResponder(input)
            #expect(SelectorMenuFocus.inputHasFocus(in: window))
            _ = window.makeFirstResponder(nil)
            #expect(!SelectorMenuFocus.inputHasFocus(in: window))
        }
    }

    /// 一扇不排进屏幕的窗,里面一个输入框。`isReleasedWhenClosed` 要关掉:不关的话 ARC 下 close 多放一次,进程当场崩
    private func withInputWindow(_ body: (NSWindow, NSTextView) -> Void) {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let input = NSTextView(frame: NSRect(x: 0, y: 0, width: 100, height: 40))
        window.contentView?.addSubview(input)
        defer { window.close() }
        body(window, input)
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

    @Test("外壳的排法:头尾不滚,中间的行放得下就只占行的高、放不下吃满剩下的;没有头尾时整张按最高封顶")
    func shellLayoutLeavesRoomForChrome() {
        _ = NSApplication.shared
        func height(rows: CGFloat, chrome: Bool) -> CGFloat {
            let host = NSHostingView(rootView: ComposerPopupShellLayout(maxHeight: 280) {
                if chrome { Color.red.frame(height: 28) } else { EmptyView() }
                ScrollView { Color.blue.frame(height: rows) }
                if chrome { Color.green.frame(height: 70) } else { EmptyView() }
            }
            .frame(width: 296))
            host.layoutSubtreeIfNeeded()
            return host.fittingSize.height
        }
        // 头 28 + 行 + 尾 70:行够短时照行的高;够长时扣掉头尾、整张封在 280
        #expect(abs(height(rows: 100, chrome: true) - 198) < 0.6, "\(height(rows: 100, chrome: true))")
        #expect(abs(height(rows: 400, chrome: true) - 280) < 0.6, "\(height(rows: 400, chrome: true))")
        #expect(abs(height(rows: 100, chrome: false) - 100) < 0.6, "\(height(rows: 100, chrome: false))")
        #expect(abs(height(rows: 400, chrome: false) - 280) < 0.6, "\(height(rows: 400, chrome: false))")
    }
}
