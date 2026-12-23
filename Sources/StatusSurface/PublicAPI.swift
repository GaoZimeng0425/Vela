/// StatusSurface — 状态浮窗与菜单联动。spec §4.13;票 07。
/// M2:补 thinking/executing/speaking 三态(CONTEXT.md「状态浮窗」全集)。
public enum SessionPhase: Sendable, Equatable {
    case idle
    case dictating(partial: String)
    /// 大脑决策中(转写已结束);detail = 模型流式吐出的文字(空 = 显示「思考中…」)
    case thinking(detail: String)
    /// 工具执行中;`awaitingApproval` = 门控要求放行(面板出放行/拒绝按钮)
    case executing(label: String, awaitingApproval: Bool)
    /// 播报中(TTS 正在念/文字常驻展示)
    case speaking(text: String)
    case error(String)
}

/// 放行卡上「始终允许」这一项(ADR-0025):`scope` 是它管什么(写在按钮旁,点之前看得到),`choose` 是点了之后调。
/// 两样捆在一起给:卡上写了范围就一定有对应的行为,不会出现「写了范围却没有按钮」或者反过来
public struct GateAlwaysOption: Sendable {
    public let scope: String
    public let choose: @MainActor () -> Void

    public init(scope: String, choose: @escaping @MainActor () -> Void) {
        self.scope = scope
        self.choose = choose
    }
}

@MainActor
public protocol StatusPresenting: AnyObject {
    /// 驱动浮窗形态;idle 触发 5s 淡出
    func show(_ phase: SessionPhase)
    /// 门控放行回调(面板上「放行」true /「拒绝」false;nil = 清除按钮态)。
    /// executing(awaitingApproval: true) 期间由 StatusPanelController 调用。
    var onGateDecision: (@MainActor (Bool) -> Void)? { get set }
    /// 「始终允许」这一项(ADR-0025):放行卡上点了就调 `choose`,`scope` 写在按钮旁;nil = 这条规则不能始终允许,卡上不出这个按钮。
    /// 与 `onGateDecision` 一样由放行中心在 `executing(awaitingApproval: true)` 之前设好
    var onGateAlways: GateAlwaysOption? { get set }
    /// Agent 会话里用户这句话的识别结果:松手后常驻浮窗顶部,便于核对说得对不对(nil = 不显示)。
    /// 新会话开场与淡出收尾时自动清掉。
    func showHeard(_ text: String?)
}

extension StatusPresenting {
    public func showHeard(_ text: String?) {}
    /// 不关心它的实现(测试替身):没有这个按钮
    public var onGateAlways: GateAlwaysOption? {
        get { nil }
        set { _ = newValue }
    }
}

/// 无 UI 占位实现。真实现见 StatusPanelController(I6);
/// 保留原因:Vela 模块 AppEnvironment 的默认参数仍引用它,I7 组装时切换。
@MainActor
public final class NoopStatusPresenter: StatusPresenting {
    public var onGateDecision: (@MainActor (Bool) -> Void)?
    public init() {}
    public func show(_ phase: SessionPhase) {}
}

extension SessionPhase {
    /// 门控放行挂起中(executing 带 awaitingApproval = true)。
    public var isGatePending: Bool {
        if case .executing(_, let waiting) = self { return waiting }
        return false
    }
}
