import KeyboardShortcuts
import SwiftUI

/// 录制一个热键的控件:KeyboardShortcuts.Recorder(它自己查系统快捷键、菜单冲突)
/// + 三个热键不得重复的校验(与用户亲手录过的指点工具键也不得重复,只跟着默认走的会让路)。组合一变(录了 / 清掉)就回调。
public struct HotkeyRecorder: View {
    private let action: HotkeyAction
    private let onChange: () -> Void

    public init(_ action: HotkeyAction, onChange: @escaping () -> Void) {
        self.action = action
        self.onChange = onChange
    }

    public var body: some View {
        KeyboardShortcuts.Recorder(action.displayName, name: action.registrationName) { _ in
            onChange()
        }
        .shortcutValidation { candidate in
            let current = { (other: HotkeyAction) in KeyboardShortcuts.getShortcut(for: other.registrationName) }
            if let other = action.conflict(with: candidate, current: current) {
                return .disallow(reason: "这个组合已用于「\(other.displayName)」,请换一个。")
            }
            if KeyboardShortcuts.getShortcut(for: .velaChatWindow) == candidate {
                return .disallow(reason: "这个组合已用于「\(ChatWindowHotkey.displayName)」,请换一个。")
            }
            if KeyboardShortcuts.getShortcut(for: .velaTodoPanel) == candidate {
                return .disallow(reason: "这个组合已用于「\(TodoPanelHotkey.displayName)」,请换一个。")
            }
            if let tool = PointingToolKeys.recordedToolKey(with: candidate) {
                return .disallow(reason: "这个组合已用于指点工具键「\(tool.displayName)」,请换一个。")
            }
            return .allow
        }
    }
}

/// 录制对话窗口热键(ADR-0021):不得与三个主热键重复(与用户亲手录过的指点工具键同理)。
public struct ChatWindowHotkeyRecorder: View {
    private let onChange: () -> Void

    public init(onChange: @escaping () -> Void) {
        self.onChange = onChange
    }

    public var body: some View {
        KeyboardShortcuts.Recorder(ChatWindowHotkey.displayName, name: .velaChatWindow) { _ in
            onChange()
        }
        .shortcutValidation { candidate in
            guard let other = ChatWindowHotkey.conflict(with: candidate) else {
                if KeyboardShortcuts.getShortcut(for: .velaTodoPanel) == candidate {
                    return .disallow(reason: "这个组合已用于「\(TodoPanelHotkey.displayName)」,请换一个。")
                }
                if let tool = PointingToolKeys.recordedToolKey(with: candidate) {
                    return .disallow(reason: "这个组合已用于指点工具键「\(tool.displayName)」,请换一个。")
                }
                return .allow
            }
            return .disallow(reason: "这个组合已用于「\(other.displayName)」,请换一个。")
        }
    }
}

/// 录制待办面板热键(ADR-0056 第 3 条;默认 ⌃⌥T,清掉就没有):不得与三个主热键、对话窗口热键重复
/// (用户亲手录过的指点工具键同理)。
public struct TodoPanelHotkeyRecorder: View {
    private let onChange: () -> Void

    public init(onChange: @escaping () -> Void) {
        self.onChange = onChange
    }

    public var body: some View {
        KeyboardShortcuts.Recorder(TodoPanelHotkey.displayName, name: .velaTodoPanel) { _ in
            onChange()
        }
        .shortcutValidation { candidate in
            if let name = TodoPanelHotkey.conflictName(with: candidate) {
                return .disallow(reason: "这个组合已用于「\(name)」,请换一个。")
            }
            if let tool = PointingToolKeys.recordedToolKey(with: candidate) {
                return .disallow(reason: "这个组合已用于指点工具键「\(tool.displayName)」,请换一个。")
            }
            return .allow
        }
    }
}
