import Foundation

/// StatusSurface 时间参数(全部相对秒;测试注入假时钟后不依赖真实时间)。
struct SurfaceTiming: Equatable, Sendable {
    /// idle 后多久开始淡出(spec §4.13:会话结束 5s 淡出)
    var fadeDelay: TimeInterval = 5
    /// 淡出动画时长(Core Animation opacity),取 DESIGN.md 的 surface-fade
    var fadeAnimationDuration: TimeInterval = DesignTokens.Motion.surfaceFadeDuration
    /// error 形态自动回 idle 的时长(工单 I6:10s)
    var errorAutoResetDelay: TimeInterval = 10
}

/// phase 迁移决策表(纯逻辑,无 AppKit;单测即迁移表)。
///
/// 语义(spec §4.13 + CONTEXT.md「状态浮窗」,M2 全集):
/// - 活跃形态(dictating/thinking/awaitingApproval/awaitingAnswer/speaking)面板常驻、取消一切待发淡出;
/// - 同形态更新只刷内容不重排(避免跳闪);跨形态进入才 present;
/// - 任意形态 → idle 排定 `fadeDelay` 淡出;待放行、等你答、告知、思考中 → idle 立刻淡出:答完的卡、停够了的告知、已经不在想的「思考中」不再挂着;
/// - error 排定 `errorAutoResetDelay` 自动回 idle;
/// - idle→idle 不重复排定。
struct TransitionPlan: Equatable, Sendable {
    /// 是否需要面板重新呈现(进入活跃形态时;同形态更新为 false,避免重排引起跳闪)
    var presentPanel = false
    /// 需要取消的待发任务
    var cancelFade = false
    var cancelErrorReset = false
    /// 新排定的任务(相对秒;nil = 不排)
    var fadeAfter: TimeInterval?
    var errorResetAfter: TimeInterval?

    static let none = TransitionPlan()
}

enum TransitionPlanner {
    /// 带 payload 的 case 不可直接做值比较,先归一到形态标签
    private enum Kind: Equatable {
        case idle, dictating, thinking, awaitingApproval, awaitingAnswer, speaking, error, notice

        init(_ phase: SessionPhase) {
            switch phase {
            case .idle: self = .idle
            case .dictating(_): self = .dictating
            case .thinking: self = .thinking
            case .awaitingApproval: self = .awaitingApproval
            case .awaitingAnswer: self = .awaitingAnswer
            case .speaking(_): self = .speaking
            case .error(_): self = .error
            case .notice: self = .notice
            }
        }
    }

    static func plan(from previous: SessionPhase, to next: SessionPhase, timing: SurfaceTiming = SurfaceTiming()) -> TransitionPlan {
        let (prev, nextKind) = (Kind(previous), Kind(next))
        switch nextKind {
        case .dictating, .thinking, .awaitingApproval, .awaitingAnswer, .speaking, .notice:
            // 活跃形态:跨形态进入才 present;同形态只刷内容。一律取消挂起的淡出/错误复位。
            return TransitionPlan(
                presentPanel: prev != nextKind,
                cancelFade: prev != nextKind,
                cancelErrorReset: true
            )
        case .error:
            return TransitionPlan(
                presentPanel: prev != .error,
                cancelFade: true,
                cancelErrorReset: true,
                errorResetAfter: timing.errorAutoResetDelay
            )
        case .idle:
            guard prev != .idle else { return .none }
            return TransitionPlan(
                cancelErrorReset: true,
                // 告知已经停够了(StatusArbiter 掌时),同样不再挂;这一轮停了还写着「思考中」就是假话
                fadeAfter: [.awaitingApproval, .awaitingAnswer, .notice, .thinking].contains(prev) ? 0 : timing.fadeDelay
            )
        }
    }
}

// MARK: - 菜单栏联动(标题 + 状态图标;App 侧接线在 I7)

/// 点开菜单后第一行的载荷:标题文案 + SF Symbol 名(随会话状态切换)。菜单栏常驻图标不随状态变,见 MenuBarSail。
public struct MenuBarUpdate: Sendable, Equatable {
    public let title: String
    public let icon: String

    public init(title: String, icon: String) {
        self.title = title
        self.icon = icon
    }
}

extension SessionPhase {
    public var menuUpdate: MenuBarUpdate {
        switch self {
        case .idle: MenuBarUpdate(title: "Vela", icon: "waveform.circle")
        case .dictating(_): MenuBarUpdate(title: "Vela(听写中…)", icon: "waveform")
        case .thinking: MenuBarUpdate(title: "Vela(思考中…)", icon: "sparkles")
        case .awaitingApproval: MenuBarUpdate(title: "Vela(待放行)", icon: "hand.raised.fill")
        case .awaitingAnswer: MenuBarUpdate(title: "Vela(等你答)", icon: "questionmark.bubble")
        case .speaking(_): MenuBarUpdate(title: "Vela(播报中)", icon: "speaker.wave.2")
        case .error(_): MenuBarUpdate(title: "Vela(出错)", icon: "exclamationmark.triangle")
        case .notice: MenuBarUpdate(title: "Vela(提示)", icon: "info.circle")
        }
    }

    public var menuTitle: String { menuUpdate.title }
}
