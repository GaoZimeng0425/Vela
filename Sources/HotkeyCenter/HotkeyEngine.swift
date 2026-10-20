import Foundation

/// 三个全局热键(ADR-0012):按住听写 / 按住 Agent / 免提切换。组合键由用户在设置里录制。
public enum HotkeyAction: String, CaseIterable, Sendable {
    case dictation, agent, handsFree

    public var displayName: String {
        switch self {
        case .dictation: "按住听写"
        case .agent: "按住 Agent"
        case .handsFree: "免提切换"
        }
    }
}

/// 按住手势纯逻辑(spec §4.2;ADR-0012)。无时钟依赖、无副作用:
/// 喂入组合键的按下 / 松开 / 时钟 tick,吐出会话热键事件。
///
/// **确认式按下**(工单 08):按下先待定;按住到阈值 → Down;阈值内松开 → Tap(只用来打断);
/// 松开时 tick 还没到但已过阈值 → 先补 Down 再 Up。不变式:Down 之后必有 Up 恰好一个——
/// 松开丢了(录制框聚焦暂停热键、改绑)时靠两处兜住:下一次按下先补松开;改绑时 `releaseAll`。
/// 组合键被独占注册(别的软件收不到),所以没有「组合键让路」一说。
/// 免提是一次性切换:按下即发 toggleHandsFree。时间只来自调用方传入的时间戳与按 `nextDeadlineMs` 喂的 tick。
public struct HotkeyEngine: Sendable {
    public struct Config: Sendable, Equatable {
        /// 确认式按下的阈值(毫秒):按住超过它才发出按下。0 = 按下立即确认。
        public let holdThresholdMs: UInt64

        public init(holdThresholdMs: UInt64 = 150) {
            self.holdThresholdMs = holdThresholdMs
        }
    }

    public private(set) var config: Config
    private var dictation = HoldGesture(down: .dictateDown, up: .dictateUp, tap: .dictateTap)
    private var agent = HoldGesture(down: .agentDown, up: .agentUp, tap: .agentTap)

    public init(config: Config = Config()) {
        self.config = config
    }

    public mutating func keyDown(_ action: HotkeyAction, at t: UInt64) -> [HotkeyEvent] {
        let confirmed = tick(at: t)
        switch action {
        case .dictation: return confirmed + dictation.press(at: t, thresholdMs: config.holdThresholdMs)
        case .agent: return confirmed + agent.press(at: t, thresholdMs: config.holdThresholdMs)
        case .handsFree: return confirmed + [HotkeyEvent(kind: .toggleHandsFree)]
        }
    }

    public mutating func keyUp(_ action: HotkeyAction, at t: UInt64) -> [HotkeyEvent] {
        let confirmed = tick(at: t)
        switch action {
        case .dictation: return confirmed + dictation.release()
        case .agent: return confirmed + agent.release()
        case .handsFree: return confirmed
        }
    }

    /// 时间走到 t:到了阈值的待定按下确认(任何事件进来前都先走一遍,tick 迟到也不丢)。
    public mutating func tick(at t: UInt64) -> [HotkeyEvent] {
        dictation.advance(to: t) + agent.advance(to: t)
    }

    /// 全部松开(改绑 / 清除组合时调用,旧组合的松开不会再来):已确认的补 Up,待定的静默作罢。
    public mutating func releaseAll(at t: UInt64) -> [HotkeyEvent] {
        tick(at: t) + dictation.abandon() + agent.abandon()
    }

    /// 改阈值:对下一次按下生效,已待定的按住按原阈值走完。
    public mutating func reconfigure(_ config: Config) {
        self.config = config
    }

    /// 有待定的按下时,调用方须在此刻喂一个 tick(nil = 无需)。
    public var nextDeadlineMs: UInt64? {
        [dictation.deadlineMs, agent.deadlineMs].compactMap { $0 }.min()
    }
}

/// 一个按住式热键:空闲 → 待定 →(到阈值)已确认 → 松开回空闲。
struct HoldGesture: Sendable {
    private enum Phase: Sendable {
        case idle
        case pending(deadlineMs: UInt64)
        case confirmed
    }

    let down: HotkeyKind
    let up: HotkeyKind
    let tap: HotkeyKind
    private var phase = Phase.idle

    init(down: HotkeyKind, up: HotkeyKind, tap: HotkeyKind) {
        self.down = down
        self.up = up
        self.tap = tap
    }

    var deadlineMs: UInt64? {
        if case .pending(let deadline) = phase { return deadline }
        return nil
    }

    /// 已在按住又来按下 = 上一次的松开丢了(组合键不会连发):先补上松开,再算这次按下。
    mutating func press(at t: UInt64, thresholdMs: UInt64) -> [HotkeyEvent] {
        let repaired = release()
        guard thresholdMs > 0 else {
            phase = .confirmed
            return repaired + [HotkeyEvent(kind: down)]
        }
        phase = .pending(deadlineMs: t + thresholdMs)
        return repaired
    }

    mutating func advance(to t: UInt64) -> [HotkeyEvent] {
        guard let deadline = deadlineMs, t >= deadline else { return [] }
        phase = .confirmed
        return [HotkeyEvent(kind: down)]
    }

    /// 松开再也不会来:已确认的补 Up(会话照常收尾),待定的静默作罢(不当点按,免得打断别的会话)。
    mutating func abandon() -> [HotkeyEvent] {
        if case .pending = phase { phase = .idle }
        return release()
    }

    /// 调用方先 `advance` 到松开时刻;此时仍待定 = 阈值内松开。
    mutating func release() -> [HotkeyEvent] {
        defer { phase = .idle }
        switch phase {
        case .idle: return []
        case .pending: return [HotkeyEvent(kind: tap)]
        case .confirmed: return [HotkeyEvent(kind: up)]
        }
    }
}
