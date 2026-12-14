import Combine
import Foundation
import AgentCore
import StatusSurface

/// 干活 Agent 的放行挂在任务卡上(ADR-0024 4.2 第 6 条;修订 ADR-0008):多个任务可以同时各等各的,
/// 按钮出在各自的卡上;等 30 分钟(取 ADR-0017 挂起队列的默认值)没人点按拒绝收尾,这个任务失败。
/// 同时只有一件在等时,状态浮窗也出按钮(语音用户不必开窗口),时限同卡片。
/// 运行被停止(卡片停止按钮、停止任务)时,它在等的放行立即以拒绝返回,不白挂。
/// 拆分之后执行类工具只在干活 Agent 手里,放行都走这里(原来主 Agent 浮窗上的 30 秒放行随之退役)。
/// 「始终允许」(ADR-0025):规则说得清范围的,卡上与浮窗上多一个按钮;它也算放行,只是回答里带一句「始终」,
/// 清单由执行器去写(它拿着权限设置)。这条规则说不清范围的(组合写法的命令等)不出这个按钮。
@MainActor
public final class TaskCardApprover: ObservableObject {
    /// 一件在等放行的任务
    public struct Pending: Sendable, Equatable, Identifiable {
        public let taskID: String
        /// 放行说明(规则表给的,如「执行命令?…」)
        public let reason: String
        /// 这条规则「始终允许」之后管什么;nil = 这条规则不能始终允许,卡上不出这个按钮
        public let alwaysScope: String?
        public var id: String { taskID }
    }

    /// 在等放行的任务,按开始等的先后
    @Published public private(set) var pending: [Pending] = []

    private let timeout: Duration
    private let status: (any StatusPresenting)?
    private var waiters: [String: CheckedContinuation<Approval, Never>] = [:]
    private var timers: [String: Task<Void, Never>] = [:]
    /// 等过时限按拒绝收尾的任务(运行器收尾时取走,写进失败说明)
    private var timedOut: Set<String> = []
    /// 浮窗上正显示着放行(按钮或「去卡上处理」的提示):归 0 时由这里收起
    private var panelShowsApprovals = false

    /// status:给了就在恰好一件在等时让浮窗也出按钮;nil = 只在卡上(单测)
    public init(timeout: Duration = .seconds(1_800), status: (any StatusPresenting)? = nil) {
        self.timeout = timeout
        self.status = status
    }

    /// 一次运行用的放行实现:onPending 在开始等时、onSettled 在等完时(放行了 true / 拒绝·超时·停止 false)回调,
    /// 运行器据此发「进入 / 离开等放行」的进度事件。
    public func approver(
        for taskID: String,
        onPending: @escaping @MainActor () -> Void = {},
        onSettled: @escaping @MainActor (Bool) -> Void = { _ in }
    ) -> any Approving {
        TaskApproval(center: self, taskID: taskID, onPending: onPending, onSettled: onSettled)
    }

    /// 卡片(或浮窗)上点了放行 / 拒绝;这件任务没在等就什么都不做。
    public func decide(taskID: String, approved: Bool) {
        resolve(taskID, approved ? .allowed : .denied)
    }

    /// 卡片(或浮窗)上点了「始终允许」:按放行处理,回答里带「始终」;这件任务没在等就什么都不做。
    public func alwaysAllow(taskID: String) {
        resolve(taskID, .always)
    }

    /// 这件任务上一次放行是不是等过时限、按拒绝收尾的(取走即清)
    public func takeTimedOut(taskID: String) -> Bool {
        timedOut.remove(taskID) != nil
    }

    /// 等多久没人处理就按拒绝收尾(写失败说明用)
    public var timeoutDescription: String {
        let seconds = Int(timeout.components.seconds)
        return seconds >= 60 ? "\(seconds / 60) 分钟" : "\(seconds) 秒"
    }

    // MARK: - 私有

    fileprivate func ask(_ taskID: String, reason: String, alwaysScope: String?) async -> Approval {
        resolve(taskID, .denied)  // 同一件任务的运行是串行的,不会同时等两个;万一有,旧的作废
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                waiters[taskID] = continuation
                pending.append(Pending(taskID: taskID, reason: reason, alwaysScope: alwaysScope))
                timers[taskID] = Task { [weak self, timeout] in
                    try? await Task.sleep(for: timeout)
                    guard !Task.isCancelled, let self, self.waiters[taskID] != nil else { return }
                    self.timedOut.insert(taskID)
                    self.resolve(taskID, .denied)
                }
                panelChanged()
                if Task.isCancelled { resolve(taskID, .denied) }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.resolve(taskID, .denied) }
        }
    }

    private func resolve(_ taskID: String, _ decision: Approval) {
        guard let continuation = waiters.removeValue(forKey: taskID) else { return }
        timers.removeValue(forKey: taskID)?.cancel()
        pending.removeAll { $0.taskID == taskID }
        panelChanged(settled: decision == .denied ? nil : decision)
        continuation.resume(returning: decision)
    }

    /// 浮窗:恰好一件在等就出那一件的按钮;多件只提示去卡上处理;归 0 时收起——
    /// 刚放行的先显示「已放行」再交回空闲(淡出时还看得到这句;别的来源在说话就接着显示它的),拒绝、超时、停止的直接交回空闲。
    /// 还有别的在等时显示剩下的那件,不被「已放行」盖掉。浮窗上谁先显示由 `StatusArbiter` 按来源排(放行排最前)。
    private func panelChanged(settled approved: Approval? = nil) {
        guard let status else { return }
        switch pending.count {
        case 0:
            status.onGateDecision = nil
            status.onGateAlways = nil
            guard panelShowsApprovals else { return }
            panelShowsApprovals = false
            if approved == .allowed { status.show(.executing(label: "已放行,执行中…", awaitingApproval: false)) }
            if approved == .always { status.show(.executing(label: "已始终允许,执行中…", awaitingApproval: false)) }
            status.show(.idle)
        case 1:
            let only = pending[0]
            status.onGateDecision = { [weak self] approved in self?.decide(taskID: only.taskID, approved: approved) }
            // 范围说明跟着按钮一起交给浮窗:浮窗上显示的是整条命令,记住的可能只是命令头
            status.onGateAlways = only.alwaysScope.map { scope in
                GateAlwaysOption(scope: scope) { [weak self] in self?.alwaysAllow(taskID: only.taskID) }
            }
            status.show(.executing(label: only.reason, awaitingApproval: true))
            panelShowsApprovals = true
        default:
            status.onGateDecision = nil
            status.onGateAlways = nil
            status.show(.executing(label: "\(pending.count) 件任务在等放行:在对话窗口的任务卡上处理", awaitingApproval: false))
            panelShowsApprovals = true
        }
    }
}

/// 一次运行的放行:转给 TaskCardApprover,前后各回调一次。
private struct TaskApproval: Approving {
    let center: TaskCardApprover
    let taskID: String
    let onPending: @MainActor () -> Void
    let onSettled: @MainActor (Bool) -> Void

    func approve(reason: String, alwaysRule: AlwaysRule?) async -> Approval {
        await onPending()
        let decision = await center.ask(taskID, reason: reason, alwaysScope: alwaysRule?.scope)
        await onSettled(decision != .denied)
        return decision
    }
}
