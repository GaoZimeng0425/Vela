import KeyboardShortcuts

extension KeyboardShortcuts.Name {
    /// 三个热键都不设初始组合(ADR-0012):用户在设置里录制,免得抢走别的软件已在用的组合。
    static let velaDictation = Self("velaDictation")
    static let velaAgent = Self("velaAgent")
    static let velaHandsFree = Self("velaHandsFree")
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
