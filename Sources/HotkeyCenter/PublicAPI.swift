/// HotkeyCenter — 热键中心。spec §4.2;ADR-0012(取代 ADR-0006 的 fn / ⌃⌥ 监听)。
/// 真实现见 `GlobalHotkeySource`(KeyboardShortcuts 注册用户录制的组合 + 按住手势);录制控件见 `HotkeyRecorder`。
public enum HotkeyKind: Sendable, Equatable {
    case dictateDown, dictateUp
    case agentDown, agentUp
    /// 点按:阈值内按下即松开(用来打断)
    case dictateTap, agentTap
    case toggleHandsFree
}

public struct HotkeyEvent: Sendable, Equatable {
    public let kind: HotkeyKind
    public init(kind: HotkeyKind) { self.kind = kind }
}

@MainActor
public protocol HotkeySourcing: AnyObject {
    var events: AsyncStream<HotkeyEvent> { get }
    /// 热替换按住手势配置(设置里改确认阈值,不重启)。
    func reconfigure(_ config: HotkeyEngine.Config)
    /// 组合被改掉 / 清掉后调用:旧组合的松开不会再来,进行中的按住就此收尾。
    func releaseAll()
}

/// 占位实现(测试 / 无热键环境)。
@MainActor
public final class NoopHotkeySource: HotkeySourcing {
    public init() {}
    public var events: AsyncStream<HotkeyEvent> { AsyncStream { $0.finish() } }
    public func reconfigure(_ config: HotkeyEngine.Config) {}
    public func releaseAll() {}
}
