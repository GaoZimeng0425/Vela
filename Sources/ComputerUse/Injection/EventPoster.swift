import CoreGraphics
import Foundation

/// CGEvent 合成抽象。单测进程里系统会静默丢弃合成事件(本机实测),
/// 所以 Paste/Keystroke 通道单测只测编排决策与 pasteboard 写(mock 本协议);
/// 真机事件效果属 HITL(M1 集成票)。
internal protocol EventPosting: AnyObject, Sendable {
    /// CGPreflightPostEventAccess:没有「设备控制/输入监控」权限时
    /// CGEvent.post 返回成功但事件被静默丢弃,必须前置判定
    var canPostEvents: Bool { get }
    /// ⌘V 配方(NemoNoise 生产验证 + spike 复验,常量勿改)
    @discardableResult
    func postCmdV() -> Bool
    /// 逐字符 keyboardSetUnicodeString(safeVirtualKey 0xCC)
    func typeText(_ text: String) async
    /// 连发退格(replaceSinceCapture 的事件侧删除)
    func postBackspaces(_ count: Int) async
}

/// 配方常量集中地 —— 两轮真机验证过的值,一个字符都不要改。
private enum Recipe {
    /// ⌘V 的 V 键 virtualKey(kVK_ANSI_V)
    static let vKey: CGKeyCode = 9
    /// keyboardSetUnicodeString 的 safeVirtualKey(NemoNoise 同款)
    static let safeVirtualKey: CGKeyCode = 0xCC
    /// 退格键 virtualKey(kVK_Delete)
    static let backspaceKey: CGKeyCode = 51
    /// keyDown → keyUp 间隔(µs)。≥1ms 防 Electron/Chromium IPC 丢事件
    static let downUpGap: useconds_t = 2_500
    /// 逐字符间隔(ms)
    static let charDelayMs: UInt64 = 3
}

/// 真机实现。事件源一律 `.hidSystemState`(看起来像真实硬件,
/// Electron/Chromium 输入层拒收 .privateState/.combinedSessionState 源的事件);
/// 投递口一律 `.cghidEventTap`。
internal final class RealEventPoster: EventPosting, @unchecked Sendable {
    var canPostEvents: Bool { CGPreflightPostEventAccess() }

    @discardableResult
    func postCmdV() -> Bool {
        // NemoNoise 生产配方(本机两轮验证):
        // .hidSystemState 源 + .cghidEventTap + 单事件 .maskCommand(down/up 同 flags),
        // 不发 flagsChanged —— session tap 与显式修饰键序列全灭(见 ADR-0007)
        let source = CGEventSource(stateID: .hidSystemState)
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: Recipe.vKey, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: Recipe.vKey, keyDown: false) else {
            return false
        }
        down.flags = .maskCommand
        // keyUp 必须带与 keyDown 相同的修饰键 flags,系统修饰键状态机才能干净收尾
        up.flags = .maskCommand
        down.post(tap: .cghidEventTap)
        usleep(Recipe.downUpGap)
        up.post(tap: .cghidEventTap)
        return true
    }

    func typeText(_ text: String) async {
        let source = CGEventSource(stateID: .hidSystemState)
        for scalar in text.unicodeScalars {
            // 5000 字 × ~4ms ≈ 20s 循环,取消必须立刻落地
            if Task.isCancelled { return }
            let utf16 = Array(String(scalar).utf16)
            if let keyDown = CGEvent(keyboardEventSource: source, virtualKey: Recipe.safeVirtualKey, keyDown: true) {
                // flags=[] 中和用户按住的修饰键
                keyDown.flags = []
                utf16.withUnsafeBufferPointer { buf in
                    keyDown.keyboardSetUnicodeString(stringLength: buf.count, unicodeString: buf.baseAddress)
                }
                keyDown.post(tap: .cghidEventTap)
            }
            try? await Task.sleep(for: .milliseconds(1))
            if let keyUp = CGEvent(keyboardEventSource: source, virtualKey: Recipe.safeVirtualKey, keyDown: false) {
                keyUp.flags = []
                utf16.withUnsafeBufferPointer { buf in
                    keyUp.keyboardSetUnicodeString(stringLength: buf.count, unicodeString: buf.baseAddress)
                }
                keyUp.post(tap: .cghidEventTap)
            }
            try? await Task.sleep(for: .milliseconds(Recipe.charDelayMs))
        }
    }

    func postBackspaces(_ count: Int) async {
        let source = CGEventSource(stateID: .hidSystemState)
        for _ in 0..<max(count, 0) {
            if Task.isCancelled { return }
            guard let down = CGEvent(keyboardEventSource: source, virtualKey: Recipe.backspaceKey, keyDown: true),
                  let up = CGEvent(keyboardEventSource: source, virtualKey: Recipe.backspaceKey, keyDown: false) else {
                continue
            }
            down.flags = []
            up.flags = []
            down.post(tap: .cghidEventTap)
            usleep(Recipe.downUpGap)
            up.post(tap: .cghidEventTap)
            try? await Task.sleep(for: .milliseconds(Recipe.charDelayMs))
        }
    }
}
