import Foundation

/// 可注入的延迟调度器:真实现走主队列 Task.sleep;测试注入假时钟推进。
@MainActor
protocol DelayScheduling: AnyObject {
    /// `delay` 秒后在 MainActor 执行 `action`;返回可取消句柄。
    /// `label` 仅用于诊断/测试断言(fade / errorReset)。
    @discardableResult
    func after(_ delay: TimeInterval, label: String, _ action: @escaping @MainActor @Sendable () -> Void) -> DelayTask
}

/// 取消句柄(可多次调用,幂等)。
@MainActor
final class DelayTask {
    private let onCancel: @MainActor () -> Void
    init(onCancel: @escaping @MainActor () -> Void) { self.onCancel = onCancel }
    func cancel() { onCancel() }
}

/// 真实现:主队列 Task.sleep(取消即失效)。
@MainActor
final class MainQueueDelayScheduler: DelayScheduling {
    func after(_ delay: TimeInterval, label: String = "", _ action: @escaping @MainActor @Sendable () -> Void) -> DelayTask {
        let task = Task { @MainActor in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            action()
        }
        return DelayTask { task.cancel() }
    }
}
