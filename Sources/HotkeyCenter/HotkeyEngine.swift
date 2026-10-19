import Foundation

/// 热键纯逻辑层(spec §4.2;ADR-0006)。无 CoreGraphics 依赖、无时钟依赖、无副作用:
/// `feed(_:)` 吃一个 `RawKeyEvent`,吐零到多个 `HotkeyEvent`。
/// tap 收发层只负责把 CGEvent 翻译成 RawKeyEvent 喂进来,并转发产出。
///
/// 职责:
/// 1. **防自环**:senderPID == ownPID 的事件(自己注入的)直接丢弃。
/// 2. **fn 双路去重**:flagsChanged(63)与 keyDown(0xB3/0xA0)在 300ms 窗口内
///    合并为同一次物理按下;同理松开也去重。
///    窗口边界:间隔 <= 300ms 判为同一物理动作的回声;> 300ms 判为新动作。
/// 3. **⌃⌥ 组合**:跨事件跟踪修饰键状态,control+alternate 从无到有 = 按下,从有到无 = 松开。
/// 4. **确认式按下**(工单 08,fn 与 ⌃⌥ 同一套):按下先待定;按住到阈值 → Down;
///    待定期出现普通键 = 别的软件的组合键,全程不发;确认后出现普通键 → Abort(之后不发 Up);
///    阈值内松开 → Tap。不变式:Down 之后必有 Up 或 Abort 恰好其一。
///    时间只来自事件时间戳与收发层按 `nextDeadlineMs` 喂入的 tick。
/// 5. **⌘⌥Space**:keyDown space 且 flags 同时含 command+alternate → toggleHandsFree。
public struct HotkeyEngine: Sendable {
    public struct Config: Sendable {
        /// fn 双路去重窗口(毫秒)。ADR-0006 定 300ms(原版机制)。
        public var dualChannelWindowMs: UInt64 = 300
        /// 确认式按下的阈值(毫秒):按住超过它才发出按下。0 = 按下立即确认。
        public var holdThresholdMs: UInt64 = 150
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
    // MARK: 确认式按下
    private var dictateHold: HoldGesture
    private var agentHold: HoldGesture

    public init(config: Config = Config(), ownPID: Int32) {
        self.config = config
        self.ownPID = ownPID
        self.dictateHold = HoldGesture(.dictate, thresholdMs: config.holdThresholdMs)
        self.agentHold = HoldGesture(.agent, thresholdMs: config.holdThresholdMs)
    }

    /// 喂入一个原始事件,返回它触发出的热键事件(可能为空)。
    public mutating func feed(_ raw: RawKeyEvent) -> [HotkeyEvent] {
        // 防自环(ADR-0006):吞掉自己 pid 发出的事件。
        guard raw.senderPID != ownPID else { return [] }
        // 按住不放的 autorepeat 噪声,不构成新的按下。
        guard !raw.isRepeat else { return [] }

        // 时间推进:到了截止的待定按下先确认(tick 或任何更晚的事件都算)
        var out = dictateHold.advance(to: raw.timestampMs) + agentHold.advance(to: raw.timestampMs)
        guard raw.channel != .tick else { return out }

        // 按住期间出现普通键 = 别的软件的组合键(fn+方向键、⌃⌥+方向键…),热键让路
        if raw.channel == .keyDown, !HotkeyCodes.fnAll.contains(raw.keyCode) {
            out += dictateHold.chorded() + agentHold.chorded()
        }

        // fn 双路(keyDown/flagsChanged 两个通道都算「转移事件」)
        if HotkeyCodes.fnAll.contains(raw.keyCode) {
            for pressed in fnTransition(pressed: raw.pressed, at: raw.timestampMs) {
                out += dictateHold.transition(pressed: pressed, at: raw.timestampMs)
            }
        }

        // ⌃⌥ 组合判定:任意通道的事件都携带完整修饰键状态。
        if let pressed = agentFlagsTransition(raw.flags) {
            out += agentHold.transition(pressed: pressed, at: raw.timestampMs)
        }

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
    /// 落在窗口内的第二份被当回声丢弃;第一份算作一次物理转移(交给确认式按下)。
    /// 物理按下/松开保持配对:若系统漏发了松开、且 >300ms 又来一次按下,
    /// 先补一次松开修复配对,再算新的按下。
    /// 返回去重后的物理转移序列(true = 按下,false = 松开)。
    private mutating func fnTransition(pressed: Bool, at t: UInt64) -> [Bool] {
        if pressed {
            if !fnPressed {
                fnPressed = true
                lastFnTransitionMs = t
                return [true]
            }
            // 已按下:窗口内的重复按下 = 另一通道的回声,丢弃。
            if let last = lastFnTransitionMs, t - last <= config.dualChannelWindowMs {
                return []
            }
            // 超出窗口又来按下:漏收了松开,修复配对后重触发。
            lastFnTransitionMs = t
            return [false, true]
        } else {
            if fnPressed {
                fnPressed = false
                lastFnTransitionMs = t
                return [false]
            }
            // 已松开状态下的松开候选:窗口内 = 另一通道回声;窗口外 = 无主杂音。都不发。
            return []
        }
    }

    // MARK: - ⌃⌥ 组合

    /// ⌃⌥ 从无到有 = 按下(true),从有到无 = 松开(false),否则 nil。
    private mutating func agentFlagsTransition(_ flags: RawEventFlags) -> Bool? {
        let active = flags.isSuperset(of: [.control, .alternate])
        defer { agentActive = active }
        if active && !agentActive { return true }
        if !active && agentActive { return false }
        return nil
    }

    /// 截止时间:有热键处于待定态时,收发层须在此刻喂一个 tick(nil = 无需)。
    public var nextDeadlineMs: UInt64? {
        [dictateHold.deadlineMs, agentHold.deadlineMs].compactMap { $0 }.min()
    }
}

/// 一个按住式热键的确认式按下(工单 08):空闲 → 待定 →(到阈值)已确认;
/// 期间出现别的软件的组合键 → 被占用(松开前什么都不发)。
struct HoldGesture: Sendable {
    /// 哪个热键:决定发出的事件种类。
    enum Key: Sendable {
        case dictate, agent

        var down: HotkeyKind { self == .dictate ? .dictateDown : .agentDown }
        var up: HotkeyKind { self == .dictate ? .dictateUp : .agentUp }
        var tap: HotkeyKind { self == .dictate ? .dictateTap : .agentTap }
        var abort: HotkeyKind { self == .dictate ? .dictateAbort : .agentAbort }
    }

    private enum Phase: Sendable {
        case idle
        case pending(sinceMs: UInt64)
        case confirmed
        /// 被别的软件的组合键占用:松开前什么都不发
        case chorded
    }

    let key: Key
    let thresholdMs: UInt64
    private var phase = Phase.idle

    init(_ key: Key, thresholdMs: UInt64) {
        self.key = key
        self.thresholdMs = thresholdMs
    }

    var deadlineMs: UInt64? {
        if case .pending(let since) = phase { return since + thresholdMs }
        return nil
    }

    /// 物理按下(true)/松开(false)。
    mutating func transition(pressed: Bool, at t: UInt64) -> [HotkeyEvent] {
        pressed ? press(at: t) : release(at: t)
    }

    /// 时间推进到 t:待定已到阈值 → 确认。
    mutating func advance(to t: UInt64) -> [HotkeyEvent] {
        guard let deadline = deadlineMs, t >= deadline else { return [] }
        phase = .confirmed
        return [HotkeyEvent(kind: key.down)]
    }

    /// 按住期间出现普通键(别的软件的组合键)。
    mutating func chorded() -> [HotkeyEvent] {
        switch phase {
        case .pending:
            phase = .chorded
            return []
        case .confirmed:
            phase = .chorded
            return [HotkeyEvent(kind: key.abort)]
        case .idle, .chorded:
            return []
        }
    }

    private mutating func press(at t: UInt64) -> [HotkeyEvent] {
        guard case .idle = phase else { return [] }
        guard thresholdMs > 0 else {
            phase = .confirmed
            return [HotkeyEvent(kind: key.down)]
        }
        phase = .pending(sinceMs: t)
        return []
    }

    private mutating func release(at t: UInt64) -> [HotkeyEvent] {
        let confirmed = advance(to: t)  // tick 迟到:已过阈值的松开先补确认
        defer { phase = .idle }
        switch phase {
        case .pending: return [HotkeyEvent(kind: key.tap)]
        case .confirmed: return confirmed + [HotkeyEvent(kind: key.up)]
        case .idle, .chorded: return []
        }
    }
}
