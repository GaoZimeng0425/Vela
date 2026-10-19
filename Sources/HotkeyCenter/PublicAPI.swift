/// HotkeyCenter — 热键中心。spec §4.2;ADR-0006。
/// 真实现见工单 I2(CGEventTap + fn 双路去重 + 三注册)。
public enum HotkeyKind: Sendable, Equatable {
    case dictateDown, dictateUp
    case agentDown, agentUp
    /// 点按(手势,非 CGEventTap):阈值内按下即松开、期间没按别的键(用来打断)
    case dictateTap, agentTap
    /// 作废:已确认按下后又按了普通键(其实是别的软件的组合键),本次会话放弃,之后不发 Up
    case dictateAbort, agentAbort
    case toggleHandsFree
}

public struct HotkeyEvent: Sendable, Equatable {
    public let kind: HotkeyKind
    public init(kind: HotkeyKind) { self.kind = kind }
}

public protocol HotkeySourcing: Sendable {
    var events: AsyncStream<HotkeyEvent> { get }
}

/// 占位实现(I0);I2 替换。
public struct NoopHotkeySource: HotkeySourcing {
    public init() {}
    public var events: AsyncStream<HotkeyEvent> { AsyncStream { $0.finish() } }
}
