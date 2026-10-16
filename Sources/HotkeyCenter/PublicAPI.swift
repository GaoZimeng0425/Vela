/// HotkeyCenter — 热键中心。spec §4.2;ADR-0006。
/// 真实现见工单 I2(CGEventTap + fn 双路去重 + 三注册)。
public enum HotkeyKind: Sendable, Equatable {
    case dictateDown, dictateUp
    case agentDown, agentUp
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
