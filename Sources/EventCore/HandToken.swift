import Foundation

/// 手令牌(ADR-0015.2 修订后的定位):全局键鼠路径的**并发保险丝**,非架构主角——
/// 主机制是 AX 后台主路 + 激活门(无人值守结构性禁走全局键鼠)。
/// 真正的稀缺资源是前台焦点:语音会话特权使用;无人值守遇 event-only 需求走三级制(推迟/挂起),不排队。
public actor HandToken {
    public enum Priority: Sendable, Equatable {
        /// 语音会话:永远插队最前(同优先级内保 FIFO)
        case voice
        /// 其他前台型会话(保险丝场景)
        case background
    }

    public enum HandTokenError: Error, Sendable, Equatable {
        /// 排队等待中被取消:不留僵尸占位
        case cancelled
    }

    private struct Waiter {
        let id: String
        /// 这一次排队的凭据:取消按它出队,迟到的取消不会误伤同 id 的下一次排队
        let ticket: UUID
        let priority: Priority
        let continuation: CheckedContinuation<Void, Error>
    }

    private var holderID: String?
    private var waiters: [Waiter] = []
    /// 等排队状况的观测方(`waitForQueue`,测试用)
    private var queueObservers: [(condition: @Sendable ([String]) -> Bool, continuation: CheckedContinuation<Void, Never>)] = []

    public init() {}

    /// 拿号;持有期间其他人排队。等待可取消(取消=出队并抛错,不占位)。
    /// 持有者负责 release(含取消路径——接线方须以 defer/取消处理器保证,否则令牌泄漏)。
    public func acquire(id: String, priority: Priority = .background) async throws {
        let ticket = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                self.enqueueUnlessCancelled(Waiter(id: id, ticket: ticket, priority: priority, continuation: continuation))
            }
        } onCancel: {
            Task { await self.cancelWaiter(ticket: ticket) }
        }
    }

    /// 还号;队列头自动获得。
    public func release(id: String) {
        guard holderID == id else { return }
        holderID = nil
        grantNext()
    }

    /// 当前持有者(无 = nil;测试/观测用)。
    public var currentHolder: String? { holderID }

    /// 排队中的 id,按将拿到号的先后(测试/观测用,不对外)。
    var queuedIDs: [String] { waiters.map(\.id) }

    /// 排队中各次排队的凭据,顺序同 `queuedIDs`(测试用,不对外)
    var queuedTickets: [UUID] { waiters.map(\.ticket) }

    /// 等到排队状况满足条件(已满足立即返回):入队、轮到(出队拿号)、取消出队后都重查。测试用,不对外
    func waitForQueue(_ condition: @escaping @Sendable ([String]) -> Bool) async {
        if condition(queuedIDs) { return }
        await withCheckedContinuation { queueObservers.append((condition, $0)) }
    }

    // MARK: - 私有

    /// 进来时已取消:取消处理器已经跑过(它的 cancelWaiter 在这段之后才轮到,找不到人),不排队也不拿号。
    /// 这段与入队在同一隔离域里一口气做完;之后才到的取消由 cancelWaiter 出队
    private func enqueueUnlessCancelled(_ waiter: Waiter) {
        guard !Task.isCancelled else {
            waiter.continuation.resume(throwing: HandTokenError.cancelled)
            return
        }
        enqueue(waiter)
    }

    private func enqueue(_ waiter: Waiter) {
        if holderID == nil, waiters.isEmpty {
            holderID = waiter.id
            waiter.continuation.resume()
            return
        }
        // voice 插队:排到第一个非 voice 等待者之前(voice 之间保先来先得)
        if waiter.priority == .voice {
            let insertAt = waiters.firstIndex { $0.priority != .voice } ?? waiters.count
            waiters.insert(waiter, at: insertAt)
        } else {
            waiters.append(waiter)
        }
        queueChanged()
    }

    private func grantNext() {
        guard holderID == nil, !waiters.isEmpty else { return }
        let next = waiters.removeFirst()
        holderID = next.id
        next.continuation.resume()
        queueChanged()
    }

    /// 按这一次排队的凭据出队;已拿到号或已出队的(迟到的取消)什么都不做。测试可直接调来模拟迟到
    func cancelWaiter(ticket: UUID) {
        if let index = waiters.firstIndex(where: { $0.ticket == ticket }) {
            let waiter = waiters.remove(at: index)
            waiter.continuation.resume(throwing: HandTokenError.cancelled)
            queueChanged()
        }
    }

    /// 队列变了:放行条件已满足的观测方
    private func queueChanged() {
        guard !queueObservers.isEmpty else { return }
        let ids = queuedIDs
        var ready: [CheckedContinuation<Void, Never>] = []
        var kept: [(condition: @Sendable ([String]) -> Bool, continuation: CheckedContinuation<Void, Never>)] = []
        for observer in queueObservers {
            if observer.condition(ids) { ready.append(observer.continuation) } else { kept.append(observer) }
        }
        queueObservers = kept
        ready.forEach { $0.resume() }
    }
}
