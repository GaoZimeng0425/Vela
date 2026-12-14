import Synchronization

extension RunningProcess {
    /// 等子进程退出,最多 `timeout`。超时 → 终止它并抛 `.timedOut`;调用方被取消(会话被打断)→ 终止它并抛
    /// `CancellationError`。两种情况都立即返回,不等子进程真的退出(它可能不理终止信号)。
    /// 顺序约定:先发终止、再放调用方返回——调用方拿到超时 / 取消时,终止已经发出。
    ///
    /// 不用 TaskGroup 竞赛:组退出前必等全部子任务,而「等子进程退出」那个子任务不响应取消,上限会形同虚设。
    public func output(within timeout: Duration) async throws -> ProcessOutput {
        let outcome = FirstOutcome<ProcessOutput>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                outcome.attach(continuation)
                guard !outcome.isSettled else { return }  // 进来前已被取消
                let timer = Task {
                    try? await Task.sleep(for: timeout)
                    outcome.settle(.failure(ProcessRunError.timedOut), beforeResume: terminate)
                }
                outcome.cancelOnSettle(timer)  // 先退出 / 先被取消时,计时器不再空睡到超时
                Task {
                    outcome.settle(.success(await waitForExit()))
                }
            }
        } onCancel: {
            outcome.settle(.failure(CancellationError()), beforeResume: terminate)
        }
    }
}

/// 先到者定结果。结果可能早于续体到(进来前已被取消),也可能晚于。
final class FirstOutcome<Value: Sendable>: Sendable {
    private struct State {
        var continuation: CheckedContinuation<Value, any Error>?
        var result: Result<Value, any Error>?
        var cleanup: Task<Void, Never>?
    }

    private let state = Mutex(State())

    var isSettled: Bool {
        state.withLock { $0.result != nil }
    }

    func attach(_ continuation: CheckedContinuation<Value, any Error>) {
        let early = state.withLock { state -> Result<Value, any Error>? in
            if state.result == nil { state.continuation = continuation }
            return state.result
        }
        if let early { continuation.resume(with: early) }
    }

    /// 结果一定下来就取消 `task`(已定则立即取消)。
    func cancelOnSettle(_ task: Task<Void, Never>) {
        let settled = state.withLock { state -> Bool in
            if state.result == nil { state.cleanup = task }
            return state.result != nil
        }
        if settled { task.cancel() }
    }

    /// 第一个结果生效并返回 true;之后的忽略并返回 false。
    /// 生效时先跑 `beforeResume`(如终止子进程),再放等结果的一方——它醒来时那一步一定已经做完
    @discardableResult
    func settle(_ result: Result<Value, any Error>, beforeResume: () -> Void = {}) -> Bool {
        let won = state.withLock { state -> (continuation: CheckedContinuation<Value, any Error>?, cleanup: Task<Void, Never>?)? in
            guard state.result == nil else { return nil }
            state.result = result
            defer {
                state.continuation = nil
                state.cleanup = nil
            }
            return (state.continuation, state.cleanup)
        }
        guard let won else { return false }
        beforeResume()
        won.continuation?.resume(with: result)
        won.cleanup?.cancel()
        return true
    }
}
