import Foundation
import GRPCCore
import GRPCProtobuf
import RemoteBridgeProto

/// 契约的推送服务(ADR-0061):只有一条推送流(Watch)。数据源由组装根适配(``RemotePushSource``):
/// 首条 snapshot(最近几分钟内推的),之后新推的(posted)逐条推。全机一份:每个监听地址各起一个服务端,注册同一个实例。
/// 停机经 ``RemoteServiceLifecycle``:在途的流以 `UNAVAILABLE`(stream_cancelled)收尾;流都不以 OK 收尾
/// (客户端把正常结束当终态、不再重开)。
@MainActor
public final class RemotePushService: Vela_Remote_V1_PushService.SimpleServiceProtocol, RemoteServiceLifecycle {
    /// 一条在途的流:事件流(转发端迭代)与续体(广播端喂)、收尾的错
    private struct OpenStream {
        let id: UUID
        let events: AsyncStream<Vela_Remote_V1_PushEvent>
        let continuation: AsyncStream<Vela_Remote_V1_PushEvent>.Continuation
        let failure: RemoteStreamFailure
    }

    private let source: any RemotePushSource
    /// 「现在」的注入口(server_time_ms 按它填;测试拨表)
    private let now: @Sendable () -> Date
    /// 在途的流(多台手机各开各的):续体在主线程上广播用,收尾通道给停机用
    private var streams: [OpenStream] = []
    private let closers = RemoteOpenStreams<Vela_Remote_V1_PushEvent>()

    public init(source: any RemotePushSource, now: @escaping @Sendable () -> Date = Date.init) {
        self.source = source
        self.now = now
    }

    // MARK: - Watch

    public func watch(
        request: Vela_Remote_V1_WatchPushesRequest,
        response: RPCWriter<Vela_Remote_V1_PushEvent>,
        context: ServerContext
    ) async throws {
        // 整份在主线程上同步取完,取的这一刻与登记是同一拍:登记之前推的在整份里,之后推的经 broadcast 逐条推
        let pushes = source.recentPushes()
        let stream = registerStream()
        defer { unregisterStream(id: stream.id) }

        try await relayRemoteStream(
            response, first: .with {
                $0.snapshot = .with { $0.pushes = pushes }
                $0.serverTimeMs = Self.milliseconds(now())
            },
            events: stream.events, context: context, finish: { stream.continuation.finish() },
            failure: stream.failure, unexpectedEnded: "推送流意外结束,请重连")
    }

    // MARK: - 停机与流的登记

    /// 停机:让所有在途的流以 `UNAVAILABLE`(stream_cancelled)收尾,客户端重开。
    /// 非隔离、同步(RemoteServer.stop() 逐个收尾后立刻关监听);续体与错都在锁保护的收尾通道里。幂等
    public nonisolated func shutdown() {
        closers.failAllAndFinish(remoteRejection(.streamCancelled, detail: "服务端停机,请重连"))
    }

    /// 登记一条流;这是第一条时订阅数据源
    private func registerStream() -> OpenStream {
        let (events, continuation) = AsyncStream.makeStream(of: Vela_Remote_V1_PushEvent.self, bufferingPolicy: .unbounded)
        let stream = OpenStream(id: UUID(), events: events, continuation: continuation, failure: RemoteStreamFailure())
        closers.add(id: stream.id, continuation: continuation, failure: stream.failure)
        // 没流打开时不订阅数据源:没有手机连着时推了也不叫
        if streams.isEmpty {
            source.onPost = { [weak self] in self?.broadcast($0) }
        }
        streams.append(stream)
        return stream
    }

    /// 注销一条流;最后一条走了就不再叫数据源
    private func unregisterStream(id: UUID) {
        streams.removeAll { $0.id == id }
        closers.remove(id: id)
        if streams.isEmpty { source.onPost = nil }
    }

    /// 在途的流还有没有(测试用)
    var hasOpenStreams: Bool { !closers.isEmpty }

    /// 新推的一条 → 每条在途的流各一份,带上发这条时的 Mac 时刻
    private func broadcast(_ push: Vela_Remote_V1_Push) {
        let event = Self.event(push, at: now())
        for stream in streams { stream.continuation.yield(event) }
    }

    // MARK: - 组消息

    private static func event(_ push: Vela_Remote_V1_Push, at date: Date) -> Vela_Remote_V1_PushEvent {
        .with {
            $0.posted = push
            $0.serverTimeMs = milliseconds(date)
        }
    }

    /// 时刻 → 毫秒(契约的时间字段统一毫秒)
    private static func milliseconds(_ date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1_000).rounded())
    }
}
