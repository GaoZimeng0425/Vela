import Foundation
import KeyboardShortcuts
import Testing
import TestTempRoot
@testable import HotkeyCenter

/// 指点的工具键(ADR-0019 第 3 条):默认组合跟着 Agent 键的修饰键走;录过的不再跟着变;与别的热键不重复。
/// `.serialized`:几条测试读写的是同一份快捷键注册表
@MainActor
@Suite("PointingToolKey", .serialized, .timeLimit(.minutes(5)))
struct PointingToolKeyTests {
    /// 录没录过的记号放这里,不碰真实的用户默认值
    private let flags = UserDefaults(suiteName: TestTempRoot.suiteName("pointing-tool-key"))!

    private var all: [KeyboardShortcuts.Name] {
        [.velaAgent, .velaDictation, .velaChatWindow] + KeyboardShortcuts.Name.pointingToolKeys
    }

    private func clearShortcuts() {
        all.forEach { KeyboardShortcuts.setShortcut(nil, for: $0) }
    }

    @Test("默认组合 = Agent 键的修饰键 + 数字;Agent 键没录、或不带修饰键,按 ⌃⌥")
    func defaultFollowsAgentModifiers() {
        let agent = KeyboardShortcuts.Shortcut(.space, modifiers: .option)
        #expect(PointingToolKey.defaultShortcut(for: .selector, agent: agent) == KeyboardShortcuts.Shortcut(.one, modifiers: .option))
        #expect(PointingToolKey.defaultShortcut(for: .lasso, agent: agent) == KeyboardShortcuts.Shortcut(.two, modifiers: .option))
        #expect(PointingToolKey.defaultShortcut(for: .screenshot, agent: agent) == KeyboardShortcuts.Shortcut(.three, modifiers: .option))
        let bare = KeyboardShortcuts.Shortcut(.one, modifiers: [.control, .option])
        #expect(PointingToolKey.defaultShortcut(for: .selector, agent: nil) == bare)
        #expect(PointingToolKey.defaultShortcut(for: .selector, agent: KeyboardShortcuts.Shortcut(.space)) == bare)
        #expect(PointingToolKey.defaultShortcut(for: .screenshot, agent: nil)
            == KeyboardShortcuts.Shortcut(.three, modifiers: [.control, .option]))
    }

    @Test("录过的工具键不跟着 Agent 键变;没录过的跟着换;清掉的当场恢复默认")
    func recordedKeysDoNotFollowTheAgentKey() throws {
        clearShortcuts()
        defer { clearShortcuts() }
        KeyboardShortcuts.setShortcut(KeyboardShortcuts.Shortcut(.space, modifiers: .option), for: .velaAgent)
        PointingToolKeys.refreshDefaults(defaults: flags)
        #expect(KeyboardShortcuts.getShortcut(for: .velaPointingSelector) == KeyboardShortcuts.Shortcut(.one, modifiers: .option))
        #expect(KeyboardShortcuts.getShortcut(for: .velaPointingLasso) == KeyboardShortcuts.Shortcut(.two, modifiers: .option))
        #expect(KeyboardShortcuts.getShortcut(for: .velaPointingScreenshot) == KeyboardShortcuts.Shortcut(.three, modifiers: .option))

        // 用户把图钉的工具键改成 ⌘1
        let custom = KeyboardShortcuts.Shortcut(.one, modifiers: .command)
        KeyboardShortcuts.setShortcut(custom, for: .velaPointingSelector)
        PointingToolKeys.userRecorded(.selector, shortcut: custom, defaults: flags)
        KeyboardShortcuts.setShortcut(KeyboardShortcuts.Shortcut(.c, modifiers: [.control, .shift]), for: .velaAgent)
        PointingToolKeys.refreshDefaults(defaults: flags)
        #expect(KeyboardShortcuts.getShortcut(for: .velaPointingSelector) == custom)
        #expect(KeyboardShortcuts.getShortcut(for: .velaPointingLasso)
            == KeyboardShortcuts.Shortcut(.two, modifiers: [.control, .shift]))
        #expect(KeyboardShortcuts.getShortcut(for: .velaPointingScreenshot)
            == KeyboardShortcuts.Shortcut(.three, modifiers: [.control, .shift]))

        KeyboardShortcuts.setShortcut(nil, for: .velaPointingSelector)
        PointingToolKeys.userRecorded(.selector, shortcut: nil, defaults: flags)
        #expect(KeyboardShortcuts.getShortcut(for: .velaPointingSelector)
            == KeyboardShortcuts.Shortcut(.one, modifiers: [.control, .shift]))
    }

    @Test("默认组合让路:撞上主热键就换 ⌃⌥ + 数字,还撞就不给默认;主热键的录制只跟亲手录过的工具键计较")
    func defaultsYieldToRecordedHotkeys() {
        clearShortcuts()
        defer { clearShortcuts() }
        // 用户把 Agent 键录成了 ⌥1:图钉的默认 ⌥1 撞车,换 ⌃⌥1;圈选照常 ⌥2
        KeyboardShortcuts.setShortcut(KeyboardShortcuts.Shortcut(.one, modifiers: .option), for: .velaAgent)
        PointingToolKeys.refreshDefaults(defaults: flags)
        #expect(KeyboardShortcuts.getShortcut(for: .velaPointingSelector) == KeyboardShortcuts.Shortcut(.one, modifiers: [.control, .option]))
        #expect(KeyboardShortcuts.getShortcut(for: .velaPointingLasso) == KeyboardShortcuts.Shortcut(.two, modifiers: .option))
        // 图钉只是跟着默认走:Agent 键要录成 ⌃⌥1 也不算跟它重复(它会让路)
        #expect(PointingToolKeys.recordedToolKey(with: KeyboardShortcuts.Shortcut(.one, modifiers: [.control, .option]), defaults: flags) == nil)
        // ⌃⌥1 又被听写键占了:图钉没有可用的默认,等用户自己录
        KeyboardShortcuts.setShortcut(KeyboardShortcuts.Shortcut(.one, modifiers: [.control, .option]), for: .velaDictation)
        PointingToolKeys.refreshDefaults(defaults: flags)
        #expect(KeyboardShortcuts.getShortcut(for: .velaPointingSelector) == nil)
        #expect(KeyboardShortcuts.getShortcut(for: .velaPointingLasso) == KeyboardShortcuts.Shortcut(.two, modifiers: .option))
        // 截图的默认 ⌥3 被对话窗口键占了:换 ⌃⌥3
        KeyboardShortcuts.setShortcut(KeyboardShortcuts.Shortcut(.three, modifiers: .option), for: .velaChatWindow)
        PointingToolKeys.refreshDefaults(defaults: flags)
        #expect(KeyboardShortcuts.getShortcut(for: .velaPointingScreenshot)
            == KeyboardShortcuts.Shortcut(.three, modifiers: [.control, .option]))
    }

    @Test("只在收音期间启用(验收 ⑤):装上监听就算空闲(重启之后也不占键);启用并装上监听后才响应;结束再停用")
    func activeTogglesEnabling() async {
        // 重启之后的状态:组合记在设置里,库里没有停用记录
        PointingToolKey.allCases.forEach {
            KeyboardShortcuts.setShortcut(PointingToolKey.defaultShortcut(for: $0, agent: nil), for: $0.name)
        }
        KeyboardShortcuts.enable(PointingToolKey.allCases.map(\.name))
        let keys = PointingToolKeys(onDown: { _ in }, onUp: { _ in })
        keys.install()
        defer { clearShortcuts() }
        // 装上监听、让出几拍(监听是异步装上的):空闲,不响应
        for _ in 0..<20 { await Task.yield() }
        #expect(KeyboardShortcuts.Name.pointingToolKeys.allSatisfy { !KeyboardShortcuts.isEnabled(for: $0) })
        keys.setActive(true)
        var enabled = false
        for _ in 0..<6000 where !enabled { // 监听是异步装上的:隔 10 毫秒看一眼,最多 60 秒
            try? await Task.sleep(for: .milliseconds(10))
            enabled = KeyboardShortcuts.Name.pointingToolKeys.allSatisfy { KeyboardShortcuts.isEnabled(for: $0) }
        }
        #expect(enabled)
        keys.setActive(false)
        #expect(KeyboardShortcuts.Name.pointingToolKeys.allSatisfy { !KeyboardShortcuts.isEnabled(for: $0) })
    }

    @Test("收音开始前重算默认:对话窗口键被录成了圈选的默认组合(没人触发刷新),启用时圈选让路")
    func activationRecomputesDefaults() {
        clearShortcuts()
        defer { clearShortcuts() }
        KeyboardShortcuts.setShortcut(KeyboardShortcuts.Shortcut(.space, modifiers: .option), for: .velaAgent)
        PointingToolKeys.refreshDefaults(defaults: flags)
        #expect(KeyboardShortcuts.getShortcut(for: .velaPointingLasso) == KeyboardShortcuts.Shortcut(.two, modifiers: .option))
        // 用户把对话窗口键录成了 ⌥2:录制控件放行(圈选只是默认),但这一次没有人触发刷新
        KeyboardShortcuts.setShortcut(KeyboardShortcuts.Shortcut(.two, modifiers: .option), for: .velaChatWindow)
        #expect(KeyboardShortcuts.getShortcut(for: .velaPointingLasso) == KeyboardShortcuts.Shortcut(.two, modifiers: .option))
        let keys = PointingToolKeys(onDown: { _ in }, onUp: { _ in })
        keys.setActive(true)
        #expect(KeyboardShortcuts.getShortcut(for: .velaPointingLasso) == KeyboardShortcuts.Shortcut(.two, modifiers: [.control, .option]))
        keys.setActive(false)
    }

    @Test("查重:主热键、对话窗口热键、另一个亲手录过的工具键占着的组合都认得出;只是默认的兄弟键不算;重录自己的不算")
    func detectsTakenCombos() throws {
        clearShortcuts()
        defer { clearShortcuts() }
        let dictation = KeyboardShortcuts.Shortcut(.one, modifiers: [.control, .option])
        KeyboardShortcuts.setShortcut(dictation, for: .velaDictation)
        #expect(PointingToolKeys.taken(by: dictation, recording: .selector) == HotkeyAction.dictation.displayName)

        let pin = KeyboardShortcuts.Shortcut(.two, modifiers: .option)
        KeyboardShortcuts.setShortcut(pin, for: .velaPointingSelector)
        #expect(PointingToolKeys.taken(by: pin, recording: .lasso, defaults: flags) == nil) // 图钉只是默认:不算占着
        PointingToolKeys.userRecorded(.selector, shortcut: pin, defaults: flags)
        #expect(PointingToolKeys.taken(by: pin, recording: .lasso, defaults: flags) == PointingToolKey.selector.displayName)
        #expect(PointingToolKeys.taken(by: pin, recording: .selector, defaults: flags) == nil)
        #expect(PointingToolKeys.toolKey(with: pin) == .selector)

        let chat = KeyboardShortcuts.Shortcut(.k, modifiers: [.command, .shift])
        KeyboardShortcuts.setShortcut(chat, for: .velaChatWindow)
        #expect(PointingToolKeys.taken(by: chat, recording: .lasso) == ChatWindowHotkey.displayName)
        #expect(PointingToolKeys.taken(by: KeyboardShortcuts.Shortcut(.nine, modifiers: .option), recording: .lasso) == nil)
    }
}
