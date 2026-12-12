import Foundation

/// 会话协调器:同一时刻只有一个会话 Task。
///
/// - 按下 = 取消当前会话 → 等它收尾(关麦、停播报、做完在途的 GUI 动作)→ 再开新会话(不抢共享的转写器);
/// - 等收尾期间就松了键:按下已是热键层确认过的「按住」,说明用户说了话却没录上 → 不开空会话,
///   回调 `onMissedUtterance` 提示重说;
/// - 点按(阈值内即松开)= `interrupt` 打断;
/// - 对话窗口打字不打断:Agent 在跑就插队,否则排在当前会话之后(ADR-0024 4.4,`runTyped`);
/// - 松键只路由给当前同种会话;免提会话只认再次切换;
/// - 热键路由调用本类方法**不 await**:事件即时处理,不会排队后被陈旧回放。
@MainActor
public final class SessionCoordinator {
    private struct Active {
        let id: UUID
        let kind: SessionKind
        let handsFree: Bool
        let release: ReleaseSignal
        let task: Task<Void, Never>
        /// 会话从哪来(观测/事件日志用;仲裁不分流——语音永远最高优先级)
        let origin: SessionOrigin
        /// 不抢占的排队者还没开始(按键仍路由给前面那一场):这时再来的打字也排在它后面,不插队——
        /// 否则后打的字会插进前面那场、先于这句被处理
        var waiting = false
    }

    /// 会话入口来源(M1 / ADR-0015.4:热键与事件在会话层统一,各自标记)
    public enum SessionOrigin: Sendable, Equatable {
        case hotkey
        case manual   // VELA_AGENT_DEMO 调试入口、菜单「重新开始对话」
        case text     // 对话窗口打字(ADR-0021)
        case chatVoice  // 对话窗口的语音按钮:点一下开录、再点一下收,只认 `finishChatVoice`
        case event    // 路由表投给 agent 节点的事件(ADR-0023;现在还没有调用方)
    }

    private let dictation: any SessionMode
    private let agent: any SessionMode
    /// 进行中的会话(结束即清空)
    private var active: Active?
    /// 有会话在进行(含排队中、收尾中)
    public var isActive: Bool { active != nil }

    /// 打断后还卡着:记下打断时的 `sessionCount`,之后仍有会话在进行且没开过新的,才算同一场卡住
    /// (打断后马上重说开了新会话,不算——不能把新会话的 Esc 也释放掉)。
    public func isStuck(since countAtInterrupt: Int) -> Bool {
        isActive && sessionCount == countAtInterrupt
    }

    /// 忙闲变化:有会话在进行 true、全部结束 false(组装层据此在会话期占用 Esc 当打断键)
    public var onActivityChanged: (@MainActor (Bool) -> Void)?

    /// 已开过多少次会话(含排队中被抢占的):调用方据此判断「等待期间有没有别的会话插进来」
    public private(set) var sessionCount = 0

    /// 等上一个会话收尾期间按住说了话、却没录上时回调(组装层接面板提示)。
    public var onMissedUtterance: (@MainActor () -> Void)?

    public init(dictation: any SessionMode, agent: any SessionMode) {
        self.dictation = dictation
        self.agent = agent
    }

    public func press(_ kind: SessionKind) {
        begin(kind, handsFree: false, origin: .hotkey) { mode, release in await mode.run(until: release) }
    }

    public func release(_ kind: SessionKind) {
        guard let active, active.kind == kind, !active.handsFree, active.origin != .chatVoice else { return }
        active.release.fire()
    }

    /// 免提(免提切换热键):没在免提收音 → 开 Agent 会话;正在免提收音 → 等同松键。
    public func toggleHandsFree() {
        if let active, active.handsFree, active.origin != .chatVoice, !active.release.isFired {
            active.release.fire()
        } else {
            begin(.agent, handsFree: true, origin: .hotkey) { mode, release in await mode.run(until: release) }
        }
    }

    /// 打断当前会话,不开新会话(热键点按即此);空闲时什么都不发生。
    public func interrupt() {
        active?.release.abandon()  // 标明是用户作废(区别于被新会话抢占)
        active?.task.cancel()
    }

    /// 跳过收音直接跑一段 Agent 流程(VELA_AGENT_DEMO 调试入口)。
    public func runAgent(_ body: @escaping @MainActor () async -> Void) {
        begin(.agent, handsFree: false, origin: .manual) { _, _ in await body() }
    }

    /// 对话窗口发来的文字(ADR-0024 4.4):不打断进行中的会话。
    /// - `steer`:先试插队——Agent 正在跑就进它的插队格,返回 true 即完事;
    /// - 没插进去(空闲、在听写、Agent 还在收音或正在收尾):排在当前会话之后开一轮,等它自己结束,不取消它。
    /// `onSkipped`:排队期间被打断或被新会话抢占、这一轮没开始时回调(文字已从输入框清掉,要让用户知道)。
    public func runTyped(
        steer: @MainActor () -> Bool,
        _ body: @escaping @MainActor () async -> Void,
        onSkipped: @escaping @MainActor () -> Void = {}
    ) {
        if let active, active.kind == .agent, !active.waiting, steer() { return }
        begin(.agent, handsFree: false, origin: .text, preempts: false, onSkipped: onSkipped) { _, _ in await body() }
    }

    /// 空闲时才开的一场 Agent 会话(菜单「重新开始对话」):有会话在进行(含排队、收尾)就不开,返回 false。
    /// 开了之后它就是当前会话:这期间打的字排在它之后,按热键照常抢占(等它收尾再开)——与运行天然串行。
    @discardableResult
    public func runWhenIdle(_ body: @escaping @MainActor () async -> Void) -> Bool {
        guard active == nil else { return false }
        begin(.agent, handsFree: false, origin: .manual) { _, _ in await body() }
        return true
    }

    /// 对话窗口语音按钮:与热键同一套仲裁(先打断进行中的会话、等它收尾、再占麦)。
    /// 收音由 `finishChatVoice` 结束(热键松开不认);按住语音热键照常抢占它。
    /// `onEnded`:这一场不论以何种方式结束(做完、被抢占、排队时就被抢先、收音前就点了停)都回调一次,
    /// 按钮据此回到麦克风。
    public func runChatVoice(
        _ body: @escaping @MainActor (ReleaseSignal) async -> Void,
        onEnded: @escaping @MainActor () -> Void
    ) {
        begin(.dictation, handsFree: false, origin: .chatVoice, onEnded: onEnded) { _, release in await body(release) }
    }

    /// 结束对话窗口的语音收音;当前不是语音按钮那一场就什么都不做。
    /// `discard`:作废已录内容(关窗等),只关麦不出字。
    public func finishChatVoice(discard: Bool = false) {
        guard let active, active.origin == .chatVoice else { return }
        if discard { active.release.abandon() } else { active.release.fire() }
    }

    /// 事件会话入口(M1 / ADR-0015.4 会话层统一):路由表投给 agent 节点的事件由此起会话(现在还没有调用方)。
    /// 与热键入口同一仲裁:语音按下即打断本会话(begin 的既有抢占),语音永远最高优先级。
    public func runEventAgent(_ body: @escaping @MainActor () async -> Void) {
        begin(.agent, handsFree: false, origin: .event) { _, _ in await body() }
    }

    /// 等当前会话结束(测试/退出前收尾用)。
    public func waitForIdle() async {
        while let task = active?.task {
            await task.value
        }
    }

    // MARK: - 私有

    private func begin(
        _ kind: SessionKind,
        handsFree: Bool,
        origin: SessionOrigin,
        preempts: Bool = true,
        onSkipped: @escaping @MainActor () -> Void = {},
        onEnded: @escaping @MainActor () -> Void = {},
        body: @escaping @MainActor (any SessionMode, ReleaseSignal) async -> Void
    ) {
        sessionCount += 1
        if active == nil { onActivityChanged?(true) }
        let previous = active?.task
        if preempts { previous?.cancel() }
        // 不抢占的排队者(打字)在开始之前不接管按键:松键、免提切换、语音按钮的收音仍路由给正在进行的那一场
        let routedTo = preempts ? nil : active
        let id = UUID()
        let release = ReleaseSignal()
        let mode = kind == .dictation ? dictation : agent
        let task = Task { @MainActor [weak self] in
            defer {
                self?.finished(id)
                onEnded()
            }
            if let previous {
                // 旧会话先收尾;排队期间自己被取消(打断 / 被抢占)时连带取消它——不抢占的排队者也不让旧会话躲过打断
                await withTaskCancellationHandler { await previous.value } onCancel: { previous.cancel() }
                if release.isAbandoned {  // 排队期间被打断 / 作废:永不开始(不开麦)
                    onSkipped()
                    return
                }
                if release.isFired {
                    // 热键按住却没录上才提示重说;语音按钮在排队时就点了停,是用户自己收的
                    if origin != .chatVoice { self?.onMissedUtterance?() }
                    return
                }
            }
            guard !Task.isCancelled else {  // 排队期间又被抢占:永不开始
                onSkipped()
                return
            }
            if routedTo != nil {  // 轮到自己了:接管按键与仲裁(此后打字可插进这一场)
                self?.takeOverRouting(id, kind: kind, handsFree: handsFree, release: release, origin: origin)
            }
            await body(mode, release)
        }
        if let routedTo {
            active = Active(id: id, kind: routedTo.kind, handsFree: routedTo.handsFree, release: routedTo.release, task: task,
                            origin: routedTo.origin, waiting: true)
        } else {
            active = Active(id: id, kind: kind, handsFree: handsFree, release: release, task: task, origin: origin)
        }
    }

    /// 排队者开始时换上自己的按键路由(任务句柄沿用原来的)。
    private func takeOverRouting(_ id: UUID, kind: SessionKind, handsFree: Bool, release: ReleaseSignal, origin: SessionOrigin) {
        guard let current = active, current.id == id else { return }
        active = Active(id: id, kind: kind, handsFree: handsFree, release: release, task: current.task, origin: origin)
    }

    private func finished(_ id: UUID) {
        guard active?.id == id else { return }
        active = nil
        onActivityChanged?(false)
    }
}
