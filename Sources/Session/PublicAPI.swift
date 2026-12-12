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

/// 会话种类(热键路由键;会话记录的开场行也按它分)。
public enum SessionKind: String, Sendable, Equatable, Codable {
    case dictation
    case agent
    /// 干活 Agent 的一次运行(ADR-0024 4.2):只出现在会话记录里,不是热键路由键。
    /// 与 agent 分开,读主 Agent 那条链时才不会把任务记录当成主链的一段
    case task
}

/// 一次性「松键」信号:先 fire 后 wait 也不丢;所在任务被取消时 wait 立即返回。
@MainActor
public final class ReleaseSignal {
    private var waiter: CheckedContinuation<Void, Never>?
    public private(set) var isFired = false
    /// 用户明确作废(Esc / 点按打断 / 关窗):收尾时丢弃已录内容;被新会话抢占不算作废
    public private(set) var isAbandoned = false

    public init() {}

    /// 作废并结束等待。只对还在等松键的生效:已松键(识别中、执行中)的不算作废,已识别的话照常出。
    public func abandon() {
        guard !isFired else { return }
        isAbandoned = true
        fire()
    }

    public func fire() {
        guard !isFired else { return }
        isFired = true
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
