import KeyboardShortcuts

extension KeyboardShortcuts.Name {
    /// 三个热键都不设初始组合(ADR-0012):用户在设置里录制,免得抢走别的软件已在用的组合。
    static let velaDictation = Self("velaDictation")
    static let velaAgent = Self("velaAgent")
    static let velaHandsFree = Self("velaHandsFree")
    /// 对话窗口开 / 关(ADR-0021):按下即切换,不走按住判定;同样不设初始组合
    public static let velaChatWindow = Self("velaChatWindow")
}

extension HotkeyAction {
    /// 当前录制的组合的显示文字(如「⌥Space」);没录 = nil。
    @MainActor
    public var comboLabel: String? {
        KeyboardShortcuts.getShortcut(for: registrationName)?.description
    }

    /// KeyboardShortcuts 里的注册名(组合由库存进用户默认值)。
    var registrationName: KeyboardShortcuts.Name {
        switch self {
        case .dictation: .velaDictation
        case .agent: .velaAgent
        case .handsFree: .velaHandsFree
        }
    }

    /// 录制校验:`candidate` 已是另一个热键的组合 → 返回那个热键(拒绝保存);重录自己的不算。
    func conflict(
        with candidate: KeyboardShortcuts.Shortcut,
        current: (HotkeyAction) -> KeyboardShortcuts.Shortcut?
    ) -> HotkeyAction? {
        Self.allCases.first { $0 != self && current($0) == candidate }
    }
}

/// 对话窗口热键的显示名与冲突校验(与三个主热键互不重复)。
public enum ChatWindowHotkey {
    public static let displayName = "对话窗口"

    @MainActor
    public static var comboLabel: String? {
        KeyboardShortcuts.getShortcut(for: .velaChatWindow)?.description
    }

    /// 热键松开时调用 `action`(切换对话窗口;不走按住判定,松开触发免按住连发)。
    @MainActor
    public static func onToggle(_ action: @escaping @MainActor () -> Void) {
        KeyboardShortcuts.onKeyUp(for: .velaChatWindow) {
            MainActor.assumeIsolated { action() }
        }
    }

    /// `candidate` 已是某个主热键的组合 → 返回那个热键。
    @MainActor
    static func conflict(with candidate: KeyboardShortcuts.Shortcut) -> HotkeyAction? {
        HotkeyAction.allCases.first { KeyboardShortcuts.getShortcut(for: $0.registrationName) == candidate }
    }
}
