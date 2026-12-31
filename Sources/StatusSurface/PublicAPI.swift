/// StatusSurface — 状态浮窗与菜单联动。spec §4.13;票 07。形态全集见 CONTEXT.md「状态浮窗」。
public enum SessionPhase: Sendable, Equatable {
    case idle
    case dictating(partial: String)
    /// 主 Agent 在忙(转写已结束);detail = 模型流式吐出的文字,调工具时是「动作名 说明」(空 = 显示「思考中…」)
    case thinking(detail: String)
    /// 在等人放行
    case awaitingApproval(ApprovalWait)
    /// 问用户的卡挂着,答了、跳过、到点才收(ADR-0070)
    case awaitingAnswer(QuestionCard)
    /// 播报中(TTS 正在念/文字常驻展示)
    case speaking(text: String)
    case error(String)
    /// 一句告知,不是出错(动没动你的键盘鼠标这类);只由 `StatusArbiter.inform` 发
    case notice(String)
}

/// 几件在等放行:决定浮窗出按钮还是只写件数
public enum ApprovalWait: Sendable, Equatable {
    /// 恰好一件:出放行卡,写它的理由(第一行是问的话,第二行起是命令)与按钮
    case one(reason: String)
    /// 几件一起等:只写件数,不出按钮(在对话窗口里一张张答)
    case several(count: Int)
}

/// 放行卡上带范围的一项(「始终允许」,ADR-0025):`scope` 是它管什么(写在按钮旁,点之前看得到),`choose` 是点了之后调。
/// 两样捆在一起给:卡上写了范围就一定有对应的行为,不会出现「写了范围却没有按钮」或者反过来
public struct GateAlwaysOption: Sendable {
    public let scope: String
    public let choose: @MainActor () -> Void

    public init(scope: String, choose: @escaping @MainActor () -> Void) {
        self.scope = scope
        self.choose = choose
    }
}

/// 放行卡上能点的几项。「始终允许」不给(高危),卡上就不出它的按钮
public struct GateChoices: Sendable {
    public let deny: @MainActor () -> Void
    public let always: GateAlwaysOption?
    public let approve: @MainActor () -> Void

    public init(deny: @escaping @MainActor () -> Void, always: GateAlwaysOption?,
                approve: @escaping @MainActor () -> Void) {
        self.deny = deny
        self.always = always
        self.approve = approve
    }
}

@MainActor
public protocol StatusPresenting: AnyObject {
    /// 驱动浮窗形态;idle 触发 5s 淡出,放行、问卡答完的 idle 立刻淡出
    func show(_ phase: SessionPhase)
    /// 放行卡上的几项(nil = 清除按钮态):放行中心在 `awaitingApproval(.one)` 之前设好,
    /// awaitingApproval(.one) 期间由 StatusPanelController 调用
    var gateChoices: GateChoices? { get set }
    /// Agent 会话里用户这句话的识别结果:松手后常驻浮窗顶部,便于核对说得对不对(nil = 不显示)。
    /// 新会话开场与淡出收尾时自动清掉。
    func showHeard(_ text: String?)
    /// 出错了但不上浮窗(对话窗口里打字的那一轮,出错写在窗口里):只让读屏念一次。
    /// 上浮窗的出错由 `show(.error)` 念,同一次出错两个别都调
    func announceError(_ message: String)
    /// 一句告知(toast):浮窗上停一会儿再重放当前的状态,只让位于放行、收音、出错(见 `StatusArbiter.inform`)。
    /// 工具声明了 `toast` 的,主 Agent 调用它时经这里出一句(ADR-0062)
    func inform(_ text: String)
}

extension StatusPresenting {
    public func showHeard(_ text: String?) {}
    public func announceError(_ message: String) {}
    public func inform(_ text: String) {}
}

/// 无 UI 占位实现。真实现见 StatusPanelController(I6);
/// 保留原因:Vela 模块 AppEnvironment 的默认参数仍引用它,I7 组装时切换。
@MainActor
public final class NoopStatusPresenter: StatusPresenting {
    public var gateChoices: GateChoices?
    public init() {}
    public func show(_ phase: SessionPhase) {}
}
