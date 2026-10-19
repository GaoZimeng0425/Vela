/// Session — 会话编排。spec §3.2/§3.3。
///
/// 骨架:热键 → `SessionCoordinator`(同一时刻只有一个会话 Task)→ `SessionMode.run(until:)`。
/// 听写、Agent 以及后续的 Edit 等都是一种 SessionMode;打断/抢占/松键重置统一为 Task 取消。

/// 一种会话模式:按下即 run,松键(或免提再次切换)时 `release` 被触发。
/// 任务被取消(新会话抢占/显式打断)时须尽快收尾,并释放共享资源(麦克风/转写器)。
@MainActor
public protocol SessionMode: AnyObject {
    func run(until release: ReleaseSignal) async
}

/// 会话种类(热键路由键)。
public enum SessionKind: Sendable, Equatable {
    case dictation
    case agent
}

/// 一次性「松键」信号:先 fire 后 wait 也不丢;所在任务被取消时 wait 立即返回。
@MainActor
public final class ReleaseSignal {
    private var waiter: CheckedContinuation<Void, Never>?
    /// 松键时刻(nil = 还没松)
    public private(set) var firedAt: ContinuousClock.Instant?

    public init() {}

    public var isFired: Bool { firedAt != nil }

    public func fire() {
        guard firedAt == nil else { return }
        firedAt = .now
        waiter?.resume()
        waiter = nil
    }

    /// 等松键;被取消也返回(调用方据 `Task.isCancelled` 区分)。
    public func wait() async {
        guard !isFired else { return }
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if isFired || Task.isCancelled {
                    continuation.resume()
                } else {
                    waiter = continuation
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.fire() }
        }
    }
}
