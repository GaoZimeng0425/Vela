import Foundation

/// 几路来源共用一个状态浮窗时按来源排先后(ADR-0024 第 6 步):放行 > 收音 > 等你答 > 主 Agent > 干活 Agent 重试 > 空闲。
/// 每路各拿一个 `presenter(for:)`,只说自己的状态;浮窗显示排在最前、还没回空闲的那一路。
/// 排在后面的一路说的话先记着,前面的回空闲时接着显示它;一路回空闲、后面也都空闲,浮窗才回空闲(淡出)。
/// 出错提示不占位:排在前面的没在说话就显示,过 `errorHold` 再把当前最前那一路的状态重放回来(浮窗不会因出错丢掉它);
/// 出错显示期间各路的新状态只记下、不上浮窗(不把出错立刻盖掉),到期由重放补上最新的那一帧;收音与放行两路例外,立即显示(主 Agent 的帧仍延后);
/// 被前面那一路盖住的出错先记着,前面那一路回空闲时补显示。不属于任何一路的出错提示(事件地基的问题等)走 `notice(_:)`,
/// 有人在说话就不盖,事后补显示。不是出错的告知走 `inform(_:)`:只让位于放行、收音、等你答、出错,只补最近一条。
/// 原话(`showHeard`)与放行卡的几项(`gateChoices`)不分路,直接交给浮窗。
@MainActor
public final class StatusArbiter {
    /// 来源,大的排前面
    public enum Source: Int, Comparable, CaseIterable, Sendable {
        /// 干活 Agent 重试模型请求(ADR-0026 4.1):排最后——别把主 Agent、收音、放行盖掉,
        /// 前面的都说完才显示它;重试结束回空闲,自动交回
        case workerRetry = 0
        case mainAgent = 1
        /// 问用户的卡(ADR-0070):挂着时主 Agent 的样子不盖它;用户说话、有事等放行时让开,完了回来
        case question = 2
        /// 收音(听写、Agent 热键、对话窗口语音按钮)
        case capture = 3
        /// 干活 Agent 等放行
        case approval = 4

        public static func < (lhs: Source, rhs: Source) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    private let panel: any StatusPresenting
    /// 出错显示多久后重放当前最前那一路的状态
    private let errorHold: Duration
    /// 每路最近一次说的(空闲的不在里面)
    private var phases: [Source: SessionPhase] = [:]
    private var channels: [Source: SourcePresenter] = [:]
    /// 被盖住、还没显示的出错(只留最近一条)
    private var deferredError: String?
    /// 第几次显示提示:重放只认最近那一次
    private var shownCount = 0
    /// 正占着浮窗停一会儿的提示(`errorHold` 还没到期)
    private var holding: Hold?
    /// 被盖住、还没显示的告知(只留最近一条)
    private var deferredInfo: String?

    private enum Hold { case error, info }

    public init(panel: any StatusPresenting, errorHold: Duration = .seconds(4)) {
        self.panel = panel
        self.errorHold = errorHold
    }

    /// 不属于任何一路的提示(事件地基的问题等):都空闲就显示;有人在说话就先记着,都说完再补显示
    public func notice(_ text: String) {
        if leadingSource == nil { showError(text) } else { deferredError = text }
    }

    /// 一句告知(不是出错):放行、收音、等你答、出错没在显示就立刻出,停够了重放当前最前那一路;否则记着,它们收了再补
    public func inform(_ text: String) {
        deferredInfo = text
        if canInform { showDeferredInfo() }
    }

    private var canInform: Bool { holding != .error && (leadingSource.map { $0 < .question } ?? true) }

    /// 被盖住还没显示的出错(测试用)
    public var pendingError: String? { deferredError }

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
        if case .error(let text) = phase {
            // 出错是一时的提示:这一路不再占位;排在它前面的没在说话就显示,否则先记着
            phases[source] = nil
            if leadingSource.map({ $0 < source }) ?? true { showError(text) } else { deferredError = text }
            return
        }
        let leaderBefore = leadingSource
        if phase == .idle { phases[source] = nil } else { phases[source] = phase }
        guard let leader = leadingSource else {
            // 都空闲了:只有刚才在前面的那一路回空闲时才收起(后面那几路本来就没显示);有被盖住的出错就补显示。
            // 出错正显示着就不收起(浮窗显示完出错自己回空闲)
            if leaderBefore == source {
                if let deferredError {
                    showError(deferredError)
                } else if deferredInfo != nil, canInform {
                    showDeferredInfo()
                } else if holding == nil {
                    panel.show(.idle)
                }
            }
            return
        }
        guard leader == source || leaderBefore == source, let current = phases[leader] else { return }
        // 提示正显示着:只记下,到期重放。收音与放行例外——用户正在说话、等放行的按钮,都不能被提示压着,立即结束提示
        if holding != nil, leader >= .capture {
            holding = nil
            shownCount += 1
        }
        let handedDown = leaderBefore == source && leader < source
        if holding != nil {
            if handedDown, let deferredError { showError(deferredError) }
            return
        }
        panel.show(current)
        // 前面那一路刚说完、轮到后面的:被盖住的出错、告知这时补显示(过一会儿再重放后面这一路)
        guard handedDown else { return }
        if let deferredError { showError(deferredError) } else if deferredInfo != nil, canInform { showDeferredInfo() }
    }

    private func showError(_ text: String) {
        deferredError = nil
        hold(.error, showing: .error(text))
    }

    private func showDeferredInfo() {
        guard let text = deferredInfo else { return }
        deferredInfo = nil
        hold(.info, showing: .notice(text))
    }

    /// 显示一句提示,过 `errorHold` 重放当前最前那一路的状态(浮窗不会停在提示上丢掉它)。
    /// 没有哪一路在说话时:出错由浮窗自己到点回空闲;告知由这里交回空闲
    private func hold(_ kind: Hold, showing phase: SessionPhase) {
        panel.show(phase)
        shownCount += 1
        let shown = shownCount
        holding = kind
        Task { @MainActor [weak self, errorHold] in
            try? await Task.sleep(for: errorHold)
            guard let self, shown == shownCount else { return }
            holding = nil
            if deferredInfo != nil, canInform {
                showDeferredInfo()
            } else if let leader = leadingSource, let current = phases[leader] {
                panel.show(current)
            } else if kind == .info {
                panel.show(.idle)
            }
        }
    }

    fileprivate var gateChoices: GateChoices? {
        get { panel.gateChoices }
        set { panel.gateChoices = newValue }
    }

    fileprivate func showHeard(_ text: String?) { panel.showHeard(text) }

    /// 只念、不上浮窗:不占位,也不管现在是谁在说话
    fileprivate func announceError(_ message: String) { panel.announceError(message) }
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

    var gateChoices: GateChoices? {
        get { arbiter?.gateChoices }
        set { arbiter?.gateChoices = newValue }
    }

    func showHeard(_ text: String?) { arbiter?.showHeard(text) }

    func announceError(_ message: String) { arbiter?.announceError(message) }

    /// 告知不按来源记,交给浮窗那一层排:哪一路说的都一样让位于放行、收音、出错
    func inform(_ text: String) { arbiter?.inform(text) }
}
