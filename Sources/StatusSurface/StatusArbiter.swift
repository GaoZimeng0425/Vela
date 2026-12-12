import Foundation

/// 几路来源共用一个状态浮窗时按来源排先后(ADR-0024 第 6 步):放行 > 收音 > 主 Agent > 空闲。
/// 每路各拿一个 `presenter(for:)`,只说自己的状态;浮窗显示排在最前、还没回空闲的那一路。
/// 排在后面的一路说的话先记着,前面的回空闲时接着显示它;一路回空闲、后面也都空闲,浮窗才回空闲(淡出)。
/// 出错提示不占位(浮窗自己过一阵回空闲)。原话(`showHeard`)与放行按钮回调(`onGateDecision`)不分路,直接交给浮窗。
@MainActor
public final class StatusArbiter {
    /// 来源,大的排前面
    public enum Source: Int, Comparable, CaseIterable, Sendable {
        case mainAgent = 1
        /// 收音(听写、Agent 热键、对话窗口语音按钮)
        case capture = 2
        /// 干活 Agent 等放行
        case approval = 3

        public static func < (lhs: Source, rhs: Source) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    private let panel: any StatusPresenting
    /// 每路最近一次说的(空闲的不在里面)
    private var phases: [Source: SessionPhase] = [:]
    private var channels: [Source: SourcePresenter] = [:]

    public init(panel: any StatusPresenting) {
        self.panel = panel
    }

    /// 这一路用的浮窗
    public func presenter(for source: Source) -> any StatusPresenting {
        if let existing = channels[source] { return existing }
        let channel = SourcePresenter(arbiter: self, source: source)
        channels[source] = channel
        return channel
    }

    /// 现在浮窗上该是哪一路(都空闲为 nil)
    public var leadingSource: Source? { phases.keys.max() }

    fileprivate func show(_ phase: SessionPhase, from source: Source) {
        if case .error = phase {
            // 出错是一时的提示(浮窗自己过一阵回空闲):这一路不再占位;排在它前面的没在说话就显示出来,
            // 之后后面那几路有新状态时照常接着显示
            phases[source] = nil
            if leadingSource.map({ $0 < source }) ?? true { panel.show(phase) }
            return
        }
        let leaderBefore = leadingSource
        if phase == .idle { phases[source] = nil } else { phases[source] = phase }
        guard let leader = leadingSource else {
            // 都空闲了:只有刚才在前面的那一路回空闲时才收起(后面那几路本来就没显示)
            if leaderBefore == source { panel.show(.idle) }
            return
        }
        if leader == source || leaderBefore == source, let current = phases[leader] { panel.show(current) }
    }

    fileprivate var gateDecision: (@MainActor (Bool) -> Void)? {
        get { panel.onGateDecision }
        set { panel.onGateDecision = newValue }
    }

    fileprivate func showHeard(_ text: String?) { panel.showHeard(text) }
}

/// 一路来源手里的浮窗
@MainActor
private final class SourcePresenter: StatusPresenting {
    private weak var arbiter: StatusArbiter?
    private let source: StatusArbiter.Source

    init(arbiter: StatusArbiter, source: StatusArbiter.Source) {
        self.arbiter = arbiter
        self.source = source
    }

    func show(_ phase: SessionPhase) { arbiter?.show(phase, from: source) }

    var onGateDecision: (@MainActor (Bool) -> Void)? {
        get { arbiter?.gateDecision }
        set { arbiter?.gateDecision = newValue }
    }

    func showHeard(_ text: String?) { arbiter?.showHeard(text) }
}
