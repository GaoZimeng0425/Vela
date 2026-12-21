import Foundation
import GRPCCore

/// 流收尾时记下的错(只认第一笔):转发端走完后以它收尾,而不是当成「流正常结束」——
/// 各条事件流(对话、放行、任务)都不以 OK 收尾,客户端把正常结束当终态、不再重开。
final class RemoteStreamFailure: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: RPCError?

    /// 记下收尾的错;已有就不改(第一笔算数)
    func fail(_ error: RPCError) {
        lock.lock()
        if stored == nil { stored = error }
        lock.unlock()
    }

    var error: RPCError? {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }
}

/// 一个服务全机一份的在途流登记表(锁保护):账只在主线程动,收尾用的续体与错是 Sendable 的——
/// 停机从任何线程都能同步收尾(RemoteServer.stop() 先逐个 shutdown 再关监听,中间不能 await)
final class RemoteOpenStreams<Event: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var closers: [UUID: (continuation: AsyncStream<Event>.Continuation, failure: RemoteStreamFailure)] = [:]

    func add(id: UUID, continuation: AsyncStream<Event>.Continuation, failure: RemoteStreamFailure) {
        lock.withLock { closers[id] = (continuation, failure) }
    }

    func remove(id: UUID) {
        lock.withLock { _ = closers.removeValue(forKey: id) }
    }

    var isEmpty: Bool { lock.withLock { closers.isEmpty } }

    /// 停机收尾:每条在途的流记一笔错、结束事件流(转发端走完后以这笔错收尾)。幂等:错只认第一笔,
    /// 续体重复 finish 无妨
    func failAllAndFinish(_ error: RPCError) {
        let snapshot = lock.withLock { Array(closers.values) }
        for closer in snapshot {
            closer.failure.fail(error)
            closer.continuation.finish()
        }
    }
}

/// 流式调用的公共一段:把事件流转发给流式响应,直到事件流走完或 RPC 被取消;两条出路都结束事件流。
/// 客户端断开、服务端停机都经取消回调报告(gRPC 不取消处理任务)。
/// 到这里流已走完:被取消的以 stream_cancelled 收尾,登记里有错的以那笔错收尾,都没有的以 stream_cancelled
/// 加一句 `unexpectedEnded` 收尾(如「对话流意外结束,请重开」)——不以 OK 收尾。
/// 转发在非隔离上下文里跑:写响应与迭代事件流不需要主线程,主线程只管往事件流里喂。
func relayRemoteStream<Event: Sendable>(
    _ response: RPCWriter<Event>,
    first: Event,
    events: AsyncStream<Event>,
    context: ServerContext,
    finish: @escaping @Sendable () -> Void,
    failure: RemoteStreamFailure,
    unexpectedEnded detail: String
) async throws {
    try await withRPCCancellationHandler {
        try await response.write(first)
        for await event in events {
            try await response.write(event)
        }
    } onCancelRPC: {
        finish()
    }
    if context.cancellation.isCancelled {
        throw remoteRejection(.streamCancelled, detail: "客户端断开或服务端停机")
    }
    if let error = failure.error { throw error }
    throw remoteRejection(.streamCancelled, detail: detail)
}
