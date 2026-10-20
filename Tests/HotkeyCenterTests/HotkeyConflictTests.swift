import AppKit
import KeyboardShortcuts
import Testing
@testable import HotkeyCenter

/// 录制校验(工单 18 / ADR-0012):三个热键的组合不得重复;与系统快捷键的冲突由 KeyboardShortcuts 自己查。
@MainActor
struct HotkeyConflictTests {
    private let optionSpace = KeyboardShortcuts.Shortcut(.space, modifiers: [.option])
    private let shiftOptionSpace = KeyboardShortcuts.Shortcut(.space, modifiers: [.shift, .option])

    @Test("与另一个热键重复 → 返回那个热键(拒绝保存)")
    func duplicateOfAnotherAction() {
        let current: [HotkeyAction: KeyboardShortcuts.Shortcut] = [.agent: optionSpace]
        #expect(HotkeyAction.dictation.conflict(with: optionSpace) { current[$0] } == .agent)
    }

    @Test("重录自己当前的组合不算冲突")
    func reRecordingOwnShortcut() {
        let current: [HotkeyAction: KeyboardShortcuts.Shortcut] = [.dictation: optionSpace]
        #expect(HotkeyAction.dictation.conflict(with: optionSpace) { current[$0] } == nil)
    }

    @Test("同一个键、修饰键不同不算重复;都没设也不冲突")
    func differentModifiersOrUnset() {
        let current: [HotkeyAction: KeyboardShortcuts.Shortcut] = [.agent: shiftOptionSpace]
        #expect(HotkeyAction.dictation.conflict(with: optionSpace) { current[$0] } == nil)
        #expect(HotkeyAction.handsFree.conflict(with: optionSpace) { _ in nil } == nil)
    }

    @Test("三个热键各用自己的名字注册(互不覆盖)")
    func distinctShortcutNames() {
        #expect(Set(HotkeyAction.allCases.map(\.registrationName)).count == HotkeyAction.allCases.count)
    }
}
