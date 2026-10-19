import Foundation

/// 会话协调器:同一时刻只有一个会话 Task。
///
/// - 按下 = 取消当前会话 → 等它收尾(关麦、停播报)→ 再开新会话(不抢共享的转写器);
/// - 松键只路由给当前同种会话;免提会话只认再次切换;
/// - 热键路由调用本类方法**不 await**:事件即时处理,不会排队后被陈旧回放。
@MainActor
public final class SessionCoordinator {
    private struct Active {
        let kind: SessionKind
        let handsFree: Bool
        let release: ReleaseSignal
        let task: Task<Void, Never>
    }

    private let dictation: any SessionMode
    private let agent: any SessionMode
    private var active: Active?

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
            if active?.task == task { active = nil }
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
        let release = ReleaseSignal()
        let mode = kind == .dictation ? dictation : agent
        let task = Task { @MainActor in
            await previous?.value  // 旧会话先收尾
            guard !Task.isCancelled else { return }  // 排队期间又被抢占:永不开始
            await body(mode, release)
        }
        active = Active(kind: kind, handsFree: handsFree, release: release, task: task)
    }
}
