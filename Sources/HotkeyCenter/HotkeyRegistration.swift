import KeyboardShortcuts

extension KeyboardShortcuts.Name {
    /// 三个热键都不设初始组合(ADR-0012):用户在设置里录制,免得抢走别的软件已在用的组合。
    static let velaDictation = Self("velaDictation")
    static let velaAgent = Self("velaAgent")
    static let velaHandsFree = Self("velaHandsFree")
    /// 会话期打断键(Esc,无修饰):只在会话进行中启用,平时停用、Esc 照常给其他应用
    static let velaSessionEscape = Self("velaSessionEscape", initial: .init(.escape))
    /// 对话窗口开 / 关(ADR-0021):按下即切换,不走按住判定;同样不设初始组合
    public static let velaChatWindow = Self("velaChatWindow")
    /// 待办面板开 / 关(ADR-0056 第 3 条):按下即开关;不设默认组合(没存过设置不自动生效)
    public static let velaTodoPanel = Self("velaTodoPanel")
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

/// 待办面板热键的显示名与冲突校验(ADR-0056 第 3 条;与三个主热键、对话窗口热键互不重复)。
public enum TodoPanelHotkey {
    public static let displayName = "待办面板"

    /// 热键松开时调用 `action`(开关待办面板)。
    @MainActor
    public static func onToggle(_ action: @escaping @MainActor () -> Void) {
        KeyboardShortcuts.onKeyUp(for: .velaTodoPanel) {
            MainActor.assumeIsolated { action() }
        }
    }

    /// `candidate` 已是某个主热键、或对话窗口热键的组合 → 返回那个热键的名字。
    @MainActor
    static func conflictName(with candidate: KeyboardShortcuts.Shortcut) -> String? {
        if let other = ChatWindowHotkey.conflict(with: candidate) { return other.displayName }
        if KeyboardShortcuts.getShortcut(for: .velaChatWindow) == candidate { return ChatWindowHotkey.displayName }
        return nil
    }
}

/// 会话期 Esc 的开关状态(纯逻辑,可单测):会话进行中且没被让出才占用。
struct EscapeGate: Equatable {
    var wanted = false
    /// 让出计数(Agent 自己按 Esc 期间;对话窗口有浮层要自己收 Esc 的时候)
    var yielded = 0
    var enabled: Bool { wanted && yielded == 0 }
}

/// 会话期 Esc 打断:Carbon 全局热键注册 Esc,只在会话进行中启用(期间别的应用收不到 Esc),
/// 会话一结束立即停用。Agent 自己按 Esc 时经 `yieldDuring` 临时让出,否则被截走还会打断本场。
/// 注册名的组合经 `initial:` 存进用户默认值(库的机制);设置里没有它的录制控件,改默认组合需同时清那条默认值。
public enum SessionEscape {
    @MainActor private static var gate = EscapeGate()

    @MainActor
    public static func install(onPress action: @escaping @MainActor () -> Void) {
        KeyboardShortcuts.onKeyDown(for: .velaSessionEscape) {
            MainActor.assumeIsolated { action() }
        }
        apply()
    }

    @MainActor
    public static func setActive(_ active: Bool) {
        gate.wanted = active
        apply()
    }

    /// 执行 `body` 期间让出 Esc(给目标应用);合成事件异步送达,发完再等一小段才收回。
    @MainActor
    public static func yieldDuring<T: Sendable>(_ body: @Sendable () async -> T) async -> T {
        gate.yielded += 1
        apply()
        let result = await body()
        try? await Task.sleep(for: .milliseconds(80))
        gate.yielded -= 1
        apply()
        return result
    }

    /// 有浮层要自己收 Esc 时让出(开着时调 beginYield,收起时调 endYield;与 yieldDuring 共用一个计数)。
    /// 不让的话,菜单开着时按 Esc 会直接打断运行,菜单自己收不到这个键
    @MainActor
    public static func beginYield() {
        gate.yielded += 1
        apply()
    }

    @MainActor
    public static func endYield() {
        gate.yielded = max(0, gate.yielded - 1)
        apply()
    }

    /// 让出计数(测试与核对用:>0 = 会话期 Esc 正让给某个浮层)
    @MainActor
    public static var yieldCount: Int { gate.yielded }

    @MainActor
    private static func apply() {
        if gate.enabled {
            KeyboardShortcuts.enable(.velaSessionEscape)
        } else {
            KeyboardShortcuts.disable(.velaSessionEscape)
        }
    }
}
