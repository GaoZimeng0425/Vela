import Foundation

/// 热键纯逻辑层(spec §4.2;ADR-0006)。无 CoreGraphics 依赖、无时钟依赖、无副作用:
/// `feed(_:)` 吃一个 `RawKeyEvent`,吐零到多个 `HotkeyEvent`。
/// tap 收发层只负责把 CGEvent 翻译成 RawKeyEvent 喂进来,并转发产出。
///
/// 职责:
/// 1. **防自环**:senderPID == ownPID 的事件(自己注入的)直接丢弃。
/// 2. **fn 双路去重**:flagsChanged(63)与 keyDown(0xB3/0xA0)在 300ms 窗口内
///    合并为同一次按下;同理松开也去重。按下/松开配对成 dictateDown/Up。
///    窗口边界:间隔 <= 300ms 判为同一物理动作的回声;> 300ms 判为新动作。
/// 3. **⌃⌥ 组合**:跨事件跟踪修饰键状态,control+alternate 从无到有 → agentDown,
///    从有到无 → agentUp(按下/松开配对)。
/// 4. **⌘⌥Space**:keyDown space 且 flags 同时含 command+alternate → toggleHandsFree。
public struct HotkeyEngine: Sendable {
    public struct Config: Sendable {
        /// fn 双路去重窗口(毫秒)。ADR-0006 定 300ms(原版机制)。
        public var dualChannelWindowMs: UInt64 = 300
        public init() {}
    }

    public let config: Config
    /// 本进程 pid,用于防自环过滤(tap 层注入;单测里随意造)。
    public let ownPID: Int32

    // MARK: fn 配对状态
    private var fnPressed = false
    private var lastFnTransitionMs: UInt64?
    // MARK: ⌃⌥ 组合状态
    private var agentActive = false

    public init(config: Config = Config(), ownPID: Int32) {
        self.config = config
        self.ownPID = ownPID
    }

    /// 喂入一个原始事件,返回它触发出的热键事件(可能为空)。
    public mutating func feed(_ raw: RawKeyEvent) -> [HotkeyEvent] {
        // 防自环(ADR-0006):吞掉自己 pid 发出的事件。
        guard raw.senderPID != ownPID else { return [] }
        // 按住不放的 autorepeat 噪声,不构成新的按下。
        guard !raw.isRepeat else { return [] }

        var out: [HotkeyEvent] = []

        // fn 双路(keyDown/flagsChanged 两个通道都算「转移事件」)
        if HotkeyCodes.fnAll.contains(raw.keyCode) {
            out += fnTransition(pressed: raw.pressed, at: raw.timestampMs)
        }

        // ⌃⌥ 组合判定:任意通道的事件都携带完整修饰键状态。
        out += agentFlagsTransition(raw.flags)

        // ⌘⌥Space:只在 keyDown 通道触发。
        if raw.channel == .keyDown,
           raw.keyCode == HotkeyCodes.space,
           raw.flags.isSuperset(of: [.command, .alternate]) {
            out.append(HotkeyEvent(kind: .toggleHandsFree))
        }

        return out
    }

    // MARK: - fn 双路去重 + 配对

    /// 一次 fn 按下或松开「转移候选」。两个通道对同一物理动作各发一份,
    /// 落在窗口内的第二份被当回声丢弃;第一份触发 dictateDown/Up。
    /// 不变式:Down 之后必有 Up(若系统漏发了松开、且 >300ms 又来一次按下,
    /// 先补一个 Up 修复配对,再发新的 Down)。
    private mutating func fnTransition(pressed: Bool, at t: UInt64) -> [HotkeyEvent] {
        if pressed {
            if !fnPressed {
                fnPressed = true
                lastFnTransitionMs = t
                return [HotkeyEvent(kind: .dictateDown)]
            }
            // 已按下:窗口内的重复按下 = 另一通道的回声,丢弃。
            if let last = lastFnTransitionMs, t - last <= config.dualChannelWindowMs {
                return []
            }
            // 超出窗口又来按下:漏收了松开,修复配对后重触发。
            lastFnTransitionMs = t
            return [HotkeyEvent(kind: .dictateUp), HotkeyEvent(kind: .dictateDown)]
        } else {
            if fnPressed {
                fnPressed = false
                lastFnTransitionMs = t
                return [HotkeyEvent(kind: .dictateUp)]
            }
            // 已松开状态下的松开候选:窗口内 = 另一通道回声;窗口外 = 无主杂音。都不发。
            return []
        }
    }

    // MARK: - ⌃⌥ 组合

    private mutating func agentFlagsTransition(_ flags: RawEventFlags) -> [HotkeyEvent] {
        let active = flags.isSuperset(of: [.control, .alternate])
        defer { agentActive = active }
        if active && !agentActive { return [HotkeyEvent(kind: .agentDown)] }
        if !active && agentActive { return [HotkeyEvent(kind: .agentUp)] }
        return []
    }
}
