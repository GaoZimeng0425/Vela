import Foundation
import GRPCCore
import GRPCProtobuf
import RemoteBridgeProto

/// 契约的放行服务(ADR-0036 第 3.5 节):放行流(Watch)与按请求编号的回答(Answer)。
/// 数据源由组装根适配(``RemoteApprovalSource``);首条 snapshot,之后按每条流自己的位置问
/// `events(after:)`,逐条推 pending / resolved。全机一份:每个监听地址各起一个服务端,注册同一个实例。
/// 停机经 ``RemoteServiceLifecycle``:在途的流以 `UNAVAILABLE`(stream_cancelled)收尾;流都不以 OK 收尾
/// (客户端把正常结束当终态、不再重开)。
@MainActor
public final class RemoteApprovalService: Vela_Remote_V1_ApprovalService.SimpleServiceProtocol, RemoteServiceLifecycle {
    /// 一条在途的流:它的位置(已派到哪条事件的序号)、事件流(转发端迭代)与续体(广播端喂)、收尾的错
    private struct OpenStream {
        let id: UUID
        var position: UInt64
        let events: AsyncStream<Vela_Remote_V1_ApprovalEvent>
        let continuation: AsyncStream<Vela_Remote_V1_ApprovalEvent>.Continuation
        let failure: RemoteStreamFailure
    }

    private let source: any RemoteApprovalSource
    /// 「现在」的注入口(server_time_ms 按它填;测试拨表)
    private let now: @Sendable () -> Date
    /// 在途的流(多台手机各开各的):账与续体在主线程上广播用,收尾通道给停机用
    private var streams: [OpenStream] = []
    private let closers = RemoteOpenStreams<Vela_Remote_V1_ApprovalEvent>()

    public init(source: any RemoteApprovalSource, now: @escaping @Sendable () -> Date = Date.init) {
        self.source = source
        self.now = now
    }

    // MARK: - Watch

    public func watch(
        request: Vela_Remote_V1_WatchApprovalsRequest,
        response: RPCWriter<Vela_Remote_V1_ApprovalEvent>,
        context: ServerContext
    ) async throws {
        // 整份在主线程上同步算完,算的这一刻与登记是同一拍:之后挂出 / 结束都经 broadcast 逐条推
        let snapshot = source.snapshot()
        let stream = registerStream(position: snapshot.sequence)
        defer { unregisterStream(id: stream.id) }

        try await relayRemoteStream(
            response, first: Vela_Remote_V1_ApprovalEvent.with {
                $0.snapshot = .with { $0.pending = snapshot.pending }
                $0.serverTimeMs = Self.milliseconds(now())
            },
            events: stream.events, context: context, finish: { stream.continuation.finish() },
            failure: stream.failure, unexpectedEnded: "放行流意外结束,请重连")
    }

    /// 首份之后的增量:按每条流自己的位置问数据源,逐条推;日志翻出去了以 stream_cancelled 收尾(客户端重开拿整份)
    private func broadcast() {
        for index in streams.indices {
            let stream = streams[index]
            if let events = source.events(after: stream.position) {
                for event in events { stream.continuation.yield(Self.event(event, at: now())) }
                if let last = events.last { streams[index].position = last.sequence }
            } else {
                stream.failure.fail(remoteRejection(.streamCancelled, detail: "放行的日志翻出去了,请重开拿整份"))
                stream.continuation.finish()
            }
        }
    }

    // MARK: - Answer

    public func answer(
        request: Vela_Remote_V1_AnswerApprovalRequest,
        context: ServerContext
    ) async throws -> Vela_Remote_V1_AnswerApprovalReply {
        guard !request.requestID.isEmpty else {
            throw remoteRejection(.badRequest, detail: "请求编号不能为空")
        }
        let decision: RemoteApprovalDecision
        switch request.decision {
        case .deny: decision = .deny
        case .allow: decision = .allow
        case .always: decision = .always
        case .allowConversation: decision = .conversation
        case .unspecified, .UNRECOGNIZED:
            throw remoteRejection(.badRequest, detail: "决定为空(UNSPECIFIED)或认不得")
        }
        switch source.answer(requestID: request.requestID, decision: decision) {
        case .answered:
            return Vela_Remote_V1_AnswerApprovalReply()
        case .notPending:
            throw remoteRejection(.approvalResolved, detail: "这次放行已结束(别处先答了、超时、运行被停)或编号不认识,无副作用")
        case .alwaysNotOffered:
            throw remoteRejection(.alwaysNotOffered, detail: "这次放行说不清范围,没有「始终允许」;请求仍挂着")
        case .conversationNotOffered:
            throw remoteRejection(.conversationNotOffered, detail: "这次放行没有「本次一直同意」;请求仍挂着")
        }
    }

    // MARK: - 停机与流的登记

    /// 停机:让所有在途的流以 `UNAVAILABLE`(stream_cancelled)收尾,客户端重开。
    /// 非隔离、同步(RemoteServer.stop() 逐个收尾后立刻关监听);续体与错都在锁保护的收尾通道里。幂等
    public nonisolated func shutdown() {
        closers.failAllAndFinish(remoteRejection(.streamCancelled, detail: "服务端停机,请重连"))
    }

    /// 登记一条流;这是第一条时订阅数据源
    private func registerStream(position: UInt64) -> OpenStream {
        let (events, continuation) = AsyncStream.makeStream(of: Vela_Remote_V1_ApprovalEvent.self, bufferingPolicy: .unbounded)
        let stream = OpenStream(id: UUID(), position: position, events: events, continuation: continuation,
                                failure: RemoteStreamFailure())
        closers.add(id: stream.id, continuation: continuation, failure: stream.failure)
        // 没流打开时不订阅数据源:没有手机连着时挂出与结束都不叫
        if streams.isEmpty {
            source.onChange = { [weak self] in self?.broadcast() }
        }
        streams.append(stream)
        return stream
    }

    /// 注销一条流;最后一条走了就不再叫数据源
    private func unregisterStream(id: UUID) {
        streams.removeAll { $0.id == id }
        closers.remove(id: id)
        if streams.isEmpty { source.onChange = nil }
    }

    /// 在途的流还有没有(测试用)
    var hasOpenStreams: Bool { !closers.isEmpty }

    // MARK: - 组消息

    /// 模块内的一条增量 → 契约的事件,带上发这条时的 Mac 时刻
    private static func event(_ event: RemoteApprovalEvent, at date: Date) -> Vela_Remote_V1_ApprovalEvent {
        .with {
            switch event.kind {
            case .pending(let request): $0.pending = request
            case .resolved(let resolved): $0.resolved = resolved
            }
            $0.serverTimeMs = Self.milliseconds(date)
        }
    }

    /// 时刻 → 毫秒(契约的时间字段统一毫秒)
    private static func milliseconds(_ date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1_000).rounded())
    }
}
