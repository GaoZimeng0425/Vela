import Foundation

/// 会话协调器:同一时刻只有一个会话 Task。
///
/// - 按下 = 取消当前会话 → 等它收尾(关麦、停播报、做完在途的 GUI 动作)→ 再开新会话(不抢共享的转写器);
/// - 等收尾期间就松了键:这次按键只起「打断」作用,不开空会话;按住够久(像是说了话却没录上)则回调
///   `onMissedUtterance` 提示重说;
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
    }

    /// 按住超过这么久才算「可能说了话」(更短的点按视为打断手势)
    static let speechThreshold: Duration = .milliseconds(400)

    private let dictation: any SessionMode
    private let agent: any SessionMode
    /// 进行中的会话(结束即清空)
    private var active: Active?

    /// 等上一个会话收尾期间按住说了话、却没录上时回调(组装层接面板提示)。
    public var onMissedUtterance: (@MainActor () -> Void)?

    public init(dictation: any SessionMode, agent: any SessionMode) {
        self.dictation = dictation
        self.agent = agent
    }

    public func press(_ kind: SessionKind) {
        begin(kind, handsFree: false) { mode, release in await mode.run(until: release) }
    }

    public func release(_ kind: SessionKind) {
        guard let active, active.kind == kind, !active.handsFree else { return }
        active.release.fire()
    }

    /// 免提(⌘⌥Space):没在免提收音 → 开 Agent 会话;正在免提收音 → 等同松键。
    public func toggleHandsFree() {
        if let active, active.handsFree, !active.release.isFired {
            active.release.fire()
        } else {
            begin(.agent, handsFree: true) { mode, release in await mode.run(until: release) }
        }
    }

    /// 打断当前会话(不开新会话)。
    public func cancel() {
        active?.task.cancel()
    }

    /// 跳过收音直接跑一段 Agent 流程(VELA_AGENT_DEMO 调试入口)。
    public func runAgent(_ body: @escaping @MainActor () async -> Void) {
        begin(.agent, handsFree: false) { _, _ in await body() }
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
        body: @escaping @MainActor (any SessionMode, ReleaseSignal) async -> Void
    ) {
        let previous = active?.task
        previous?.cancel()
        let id = UUID()
        let release = ReleaseSignal()
        let pressedAt = ContinuousClock.now
        let mode = kind == .dictation ? dictation : agent
        let task = Task { @MainActor [weak self] in
            defer { self?.finished(id) }
            if let previous {
                await previous.value  // 旧会话先收尾
                if let firedAt = release.firedAt {
                    if firedAt - pressedAt >= Self.speechThreshold { self?.onMissedUtterance?() }
                    return
                }
            }
            guard !Task.isCancelled else { return }  // 排队期间又被抢占:永不开始
            await body(mode, release)
        }
        active = Active(id: id, kind: kind, handsFree: handsFree, release: release, task: task)
    }

    private func finished(_ id: UUID) {
        if active?.id == id { active = nil }
    }
}
