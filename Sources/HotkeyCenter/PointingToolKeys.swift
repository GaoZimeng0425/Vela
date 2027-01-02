import AppKit
import KeyboardShortcuts
import SwiftUI

extension KeyboardShortcuts.Name {
    /// 指点的工具键(ADR-0019 第 3 条)。不设 `initial`:默认组合跟着 Agent 热键的修饰键走,
    /// 由 `PointingToolKeys` 在会话开始时补上。第一件原是图钉,2026-12-29 起归选择器
    /// (ADR-0050):存储名不变,用户给图钉录过的组合原样归选择器用
    static let velaPointingSelector = Self("velaPointingPin")
    static let velaPointingLasso = Self("velaPointingLasso")
    static let velaPointingScreenshot = Self("velaPointingScreenshot")
    static let velaPointingArrow = Self("velaPointingArrow")
}

/// 指点的工具键(ADR-0019 第 3 条):Agent 修饰键 + 数字,按住即装填、松手即卸。只在 Agent 收音期间启用,
/// 空闲时不占键(别的应用照常收到这个组合)。免提也是瞬按同一组合——会话期独占系统数字键会抢用户在别处的输入
public enum PointingToolKey: Int, CaseIterable, Sendable {
    case selector = 1
    case lasso = 2
    case screenshot = 3
    case arrow = 4

    public var displayName: String {
        switch self {
        case .selector: "选择器"
        case .lasso: "圈选"
        case .screenshot: "截图"
        case .arrow: "箭头"
        }
    }

    /// 数字键上的数字;工具栏上印的就是它(工具键身兼图例)
    public var number: Int { rawValue }

    var name: KeyboardShortcuts.Name {
        switch self {
        case .selector: .velaPointingSelector
        case .lasso: .velaPointingLasso
        case .screenshot: .velaPointingScreenshot
        case .arrow: .velaPointingArrow
        }
    }

    private var key: KeyboardShortcuts.Key {
        switch self {
        case .selector: .one
        case .lasso: .two
        case .screenshot: .three
        case .arrow: .four
        }
    }

    /// 没录过时的默认组合:Agent 热键的修饰键 + 数字键——按住 Agent 键说话时按数字,系统交付的正是这个组合。
    /// Agent 键没录、或它不带修饰键,按 ⌃⌥
    public static func defaultShortcut(
        for key: PointingToolKey, agent: KeyboardShortcuts.Shortcut?
    ) -> KeyboardShortcuts.Shortcut {
        var modifiers = agent?.modifiers ?? []
        if modifiers.isEmpty { modifiers = [.control, .option] }
        return KeyboardShortcuts.Shortcut(key.key, modifiers: modifiers)
    }

    /// 默认组合里第一个没被别的热键占着的:Agent 键的修饰键 + 数字;撞了(用户把 Agent 键录成了 ⌥1、
    /// 或听写键恰好是 ⌥2)换 ⌃⌥ + 数字;还撞就不给默认,留给用户录——默认不能跟用户亲手录的主热键抢键
    public static func freeDefault(
        for key: PointingToolKey, agent: KeyboardShortcuts.Shortcut?, isTaken: (KeyboardShortcuts.Shortcut) -> Bool
    ) -> KeyboardShortcuts.Shortcut? {
        [defaultShortcut(for: key, agent: agent), defaultShortcut(for: key, agent: nil)].first { !isTaken($0) }
    }
}

/// 指点的工具键(ADR-0019 第 3 条):按下、松开各报一次;会话开始启用、结束停用;
/// 没录过的补默认组合。按住判定用松开事件,与 `GlobalHotkeySource` 同款机制
@MainActor
public final class PointingToolKeys {
    private let onDown: @MainActor (PointingToolKey) -> Void
    private let onUp: @MainActor (PointingToolKey) -> Void
    private var listeners: [Task<Void, Never>] = []

    public init(onDown: @escaping @MainActor (PointingToolKey) -> Void, onUp: @escaping @MainActor (PointingToolKey) -> Void) {
        self.onDown = onDown
        self.onUp = onUp
    }

    /// 开始听按下与松开(装一次)。装上就是空闲:先停用——库的停用状态只在内存里、不跨启动保留,
    /// 组合却记在设置里:不在这一步停用,下次启动 ⌥1 / ⌥2 一启动就占着,要等第一场收音结束才放
    public func install() {
        guard listeners.isEmpty else { return }
        KeyboardShortcuts.disable(PointingToolKey.allCases.map(\.name))
        listeners = PointingToolKey.allCases.map { key in
            Task { @MainActor [weak self] in
                for await type in KeyboardShortcuts.events(for: key.name) {
                    guard let self else { return }
                    if type == .keyDown {
                        self.onDown(key)
                    } else {
                        self.onUp(key)
                    }
                }
            }
        }
    }

    /// 会话开始启用、结束停用。启用前把没录过的重算一遍默认组合:它跟着 Agent 键走,主热键或对话窗口键
    /// 改过就得让路——在这里重算,不指望设置页每个录制控件都记得触发刷新(工具键空闲时是停用的,
    /// 所以设置里一时显示着旧默认也不会有两个组合同时生效)
    public func setActive(_ active: Bool) {
        if active { Self.refreshDefaults() }
        for key in PointingToolKey.allCases {
            if active {
                KeyboardShortcuts.enable(key.name)
            } else {
                KeyboardShortcuts.disable(key.name)
            }
        }
    }

    /// 当前组合的显示文字(如「⌥1」)
    public static func comboLabel(for key: PointingToolKey) -> String? {
        KeyboardShortcuts.getShortcut(for: key.name)?.description
    }

    /// 没有组合的补上默认的(没被别的热键占着的那个;都被占着就不补,这个键要用户自己录)
    static func ensureDefault(_ key: PointingToolKey) {
        guard KeyboardShortcuts.getShortcut(for: key.name) == nil else { return }
        if let shortcut = freeDefault(key, agent: KeyboardShortcuts.getShortcut(for: .velaAgent), defaults: .standard) {
            KeyboardShortcuts.setShortcut(shortcut, for: key.name)
        }
    }

    /// 没被别的热键占着的默认组合(查重时自己不算)
    private static func freeDefault(
        _ key: PointingToolKey, agent: KeyboardShortcuts.Shortcut?, defaults: UserDefaults
    ) -> KeyboardShortcuts.Shortcut? {
        PointingToolKey.freeDefault(
            for: key, agent: agent, isTaken: { taken(by: $0, recording: key, defaults: defaults) != nil })
    }

    /// 用户在设置里录了(`shortcut` 有值)或清掉了(nil)。录过的不再跟着 Agent 键走;清掉的当场恢复默认
    static func userRecorded(_ key: PointingToolKey, shortcut: KeyboardShortcuts.Shortcut?, defaults: UserDefaults = .standard) {
        if shortcut != nil {
            defaults.set(true, forKey: recordedKey(key))
        } else {
            defaults.removeObject(forKey: recordedKey(key))
            ensureDefault(key)
        }
    }

    /// Agent 热键改了:没手动录过的工具键跟着换成新的默认组合
    public static func refreshDefaults() {
        refreshDefaults(defaults: .standard)
    }

    static func refreshDefaults(defaults: UserDefaults) {
        let agent = KeyboardShortcuts.getShortcut(for: .velaAgent)
        for key in PointingToolKey.allCases where !defaults.bool(forKey: recordedKey(key)) {
            KeyboardShortcuts.setShortcut(freeDefault(key, agent: agent, defaults: defaults), for: key.name)
        }
    }

    /// `candidate` 已经是哪个热键的组合:三个主热键、对话窗口热键、待办面板热键、另一个**用户亲手录过的**工具键。
    /// 只跟着默认走的兄弟键不算(录完它会自己让路);重录自己不算
    static func taken(
        by candidate: KeyboardShortcuts.Shortcut, recording key: PointingToolKey, defaults: UserDefaults = .standard
    ) -> String? {
        if let main = HotkeyAction.allCases.first(where: { KeyboardShortcuts.getShortcut(for: $0.registrationName) == candidate }) {
            return main.displayName
        }
        if KeyboardShortcuts.getShortcut(for: .velaChatWindow) == candidate { return ChatWindowHotkey.displayName }
        if KeyboardShortcuts.getShortcut(for: .velaTodoPanel) == candidate { return TodoPanelHotkey.displayName }
        return PointingToolKey.allCases.first {
            $0 != key && defaults.bool(forKey: recordedKey($0)) && KeyboardShortcuts.getShortcut(for: $0.name) == candidate
        }?.displayName
    }

    /// `candidate` 已是某个工具键的当前组合
    static func toolKey(with candidate: KeyboardShortcuts.Shortcut) -> PointingToolKey? {
        PointingToolKey.allCases.first { KeyboardShortcuts.getShortcut(for: $0.name) == candidate }
    }

    /// `candidate` 已被**用户亲手录过**的工具键占着:主热键与对话窗口热键的录制控件据此拒绝与它重复。
    /// 只跟着默认走的工具键不算——用户把 Agent 键录成 ⌥1 时,图钉的默认会自己让路(见 `freeDefault`)
    static func recordedToolKey(
        with candidate: KeyboardShortcuts.Shortcut, defaults: UserDefaults = .standard
    ) -> PointingToolKey? {
        toolKey(with: candidate).flatMap { defaults.bool(forKey: recordedKey($0)) ? $0 : nil }
    }

    private static func recordedKey(_ key: PointingToolKey) -> String { "vela.pointingToolKey.recorded.\(key.rawValue)" }
}

/// 录制一个指点工具键(ADR-0019 第 3 条):不得与三个主热键、对话窗口热键、另一个工具键重复。清掉 = 恢复默认
public struct PointingToolKeyRecorder: View {
    private let key: PointingToolKey
    private let onChange: () -> Void

    public init(_ key: PointingToolKey, onChange: @escaping () -> Void) {
        self.key = key
        self.onChange = onChange
    }

    public var body: some View {
        KeyboardShortcuts.Recorder(key.displayName, name: key.name) { shortcut in
            MainActor.assumeIsolated {
                PointingToolKeys.userRecorded(key, shortcut: shortcut)
                onChange()
            }
        }
        .shortcutValidation { candidate in
            guard let taken = PointingToolKeys.taken(by: candidate, recording: key) else { return .allow }
            return .disallow(reason: "这个组合已用于「\(taken)」,请换一个。")
        }
    }
}

extension KeyboardShortcuts.Name {
    /// 指点的工具键都在这(主热键的录制控件据此拒绝与它重复)
    static var pointingToolKeys: [KeyboardShortcuts.Name] { PointingToolKey.allCases.map(\.name) }
}
