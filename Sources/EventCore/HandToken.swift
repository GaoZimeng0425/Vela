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
        let priority: Priority
        let continuation: CheckedContinuation<Void, Error>
    }

    private var holderID: String?
    private var waiters: [Waiter] = []

    public init() {}

    /// 拿号;持有期间其他人排队。等待可取消(取消=出队并抛错,不占位)。
    /// 持有者负责 release(含取消路径——接线方须以 defer/取消处理器保证,否则令牌泄漏)。
    public func acquire(id: String, priority: Priority = .background) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                self.enqueue(Waiter(id: id, priority: priority, continuation: continuation))
            }
        } onCancel: {
            Task { await self.cancelWaiter(id: id) }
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

    // MARK: - 私有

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
    }

    private func grantNext() {
        guard holderID == nil, !waiters.isEmpty else { return }
        let next = waiters.removeFirst()
        holderID = next.id
        next.continuation.resume()
    }

    private func cancelWaiter(id: String) {
        if let index = waiters.firstIndex(where: { $0.id == id }) {
            let waiter = waiters.remove(at: index)
            waiter.continuation.resume(throwing: HandTokenError.cancelled)
        }
    }
}
