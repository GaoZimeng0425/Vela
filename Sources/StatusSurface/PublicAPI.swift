/// StatusSurface — 状态浮窗与菜单联动。spec §4.13;票 07。
/// 真实现见工单 I6(NSPanel nonactivating/floating 单窗多态)。
public enum SessionPhase: Sendable, Equatable {
    case idle
    case dictating(partial: String)
    case error(String)
    // M2 预留(spec §4.13),M1 骨架先占位:
    // case thinking
    // case executing(rows: [ToolRow])
    // case speaking(text: String)
}

@MainActor
public protocol StatusPresenting: AnyObject {
    /// 驱动浮窗形态;idle 触发 5s 淡出
    func show(_ phase: SessionPhase)
}

/// 无 UI 占位实现。真实现见 StatusPanelController(I6);
/// 保留原因:VoiceOS 模块 AppEnvironment 的默认参数仍引用它,I7 组装时切换。
@MainActor
public final class NoopStatusPresenter: StatusPresenting {
    public init() {}
    public func show(_ phase: SessionPhase) {}
}
