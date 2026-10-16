/// Session — 会话编排。spec §3.2;工单 I7。
/// M1 骨架只放协议占位;真实现 DictationFlow 由 I7 写。
@MainActor
public protocol SessionControlling: AnyObject {
    /// 热键按下(听写)
    func startDictation() async
    /// 热键松开(听写)
    func finishDictation() async
}

/// 占位实现(I0);I7 替换。
@MainActor
public final class NoopSession: SessionControlling {
    public init() {}
    public func startDictation() async {}
    public func finishDictation() async {}
}
