import Foundation
import GRPCCore
import GRPCProtobuf
import RemoteBridgeProto

/// 契约的提问服务(ADR-0070):提问流(Watch)与按请求编号的回答(Answer)。数据源由组装根适配(``RemoteQuestionSource``)。
/// 全机一份:每个监听地址各起一个服务端,注册同一个实例。停机经 ``RemoteServiceLifecycle``:在途的流以
/// `UNAVAILABLE`(stream_cancelled)收尾;流都不以 OK 收尾(客户端把正常结束当终态、不再重开)
@MainActor
public final class RemoteQuestionService: Vela_Remote_V1_QuestionService.SimpleServiceProtocol, RemoteServiceLifecycle {
    /// 一条在途的流:事件流(转发端迭代)与续体(广播端喂)、收尾的错
    private struct OpenStream {
        let id: UUID
        let events: AsyncStream<Vela_Remote_V1_QuestionEvent>
        let continuation: AsyncStream<Vela_Remote_V1_QuestionEvent>.Continuation
        let failure: RemoteStreamFailure
    }

    private let source: any RemoteQuestionSource
    /// 「现在」的注入口(server_time_ms 按它填;测试拨表)
    private let now: @Sendable () -> Date
    /// 在途的流(多台手机各开各的):续体在主线程上广播用,收尾通道给停机用
    private var streams: [OpenStream] = []
    private let closers = RemoteOpenStreams<Vela_Remote_V1_QuestionEvent>()

    public init(source: any RemoteQuestionSource, now: @escaping @Sendable () -> Date = Date.init) {
        self.source = source
        self.now = now
    }

    // MARK: - Watch

    public func watch(
        request: Vela_Remote_V1_WatchQuestionsRequest,
        response: RPCWriter<Vela_Remote_V1_QuestionEvent>,
        context: ServerContext
    ) async throws {
        // 取首条与登记是同一拍:登记之前挂出的在首条里,之后的经 broadcast 逐条推
        let snapshot = Vela_Remote_V1_QuestionSnapshot.with {
            if let pending = source.pending { $0.pending = pending }
        }
        let stream = registerStream()
        defer { unregisterStream(id: stream.id) }

        try await relayRemoteStream(
            response, first: event(.snapshot(snapshot)),
            events: stream.events, context: context, finish: { stream.continuation.finish() },
            failure: stream.failure, unexpectedEnded: "提问流意外结束,请重连")
    }

    // MARK: - Answer

    public func answer(
        request: Vela_Remote_V1_AnswerQuestionRequest,
        context: ServerContext
    ) async throws -> Vela_Remote_V1_AnswerQuestionReply {
        guard !request.requestID.isEmpty else {
            throw remoteRejection(.badRequest, detail: "请求编号不能为空")
        }
        let reply: RemoteQuestionReply
        switch request.reply {
        case .selection(let selection): reply = .selection(selection.selected.map(Int.init), custom: selection.custom)
        case .skip: reply = .skip
        case nil: throw remoteRejection(.badRequest, detail: "没给回答,也没说跳过")
        }
        switch source.answer(requestID: request.requestID, reply: reply) {
        case .answered:
            return Vela_Remote_V1_AnswerQuestionReply()
        case .notPending:
            throw remoteRejection(.questionResolved, detail: "这次提问已结束(别处先答了、超时、运行被停)或编号不认识,无副作用")
        case .invalid:
            throw remoteRejection(.badRequest, detail: "什么都没选也没写、选的不在选项里,或单选给了不止一个;卡仍挂着")
        }
    }

    // MARK: - 停机与流的登记

    /// 停机:让所有在途的流以 `UNAVAILABLE`(stream_cancelled)收尾,客户端重开。
    /// 非隔离、同步(RemoteServer.stop() 逐个收尾后立刻关监听);续体与错都在锁保护的收尾通道里。幂等
    public nonisolated func shutdown() {
        closers.failAllAndFinish(remoteRejection(.streamCancelled, detail: "服务端停机,请重连"))
    }

    /// 登记一条流;这是第一条时订阅数据源
    private func registerStream() -> OpenStream {
        let (events, continuation) = AsyncStream.makeStream(of: Vela_Remote_V1_QuestionEvent.self, bufferingPolicy: .unbounded)
        let stream = OpenStream(id: UUID(), events: events, continuation: continuation, failure: RemoteStreamFailure())
        closers.add(id: stream.id, continuation: continuation, failure: stream.failure)
        if streams.isEmpty {
            source.onEvent = { [weak self] in self?.broadcast($0) }
        }
        streams.append(stream)
        return stream
    }

    /// 注销一条流;最后一条走了就不再叫数据源
    private func unregisterStream(id: UUID) {
        streams.removeAll { $0.id == id }
        closers.remove(id: id)
        if streams.isEmpty { source.onEvent = nil }
    }

    private func broadcast(_ kind: Vela_Remote_V1_QuestionEvent.OneOf_Kind) {
        let event = event(kind)
        for stream in streams { stream.continuation.yield(event) }
    }

    /// 带上发这条时的 Mac 时刻(毫秒)
    private func event(_ kind: Vela_Remote_V1_QuestionEvent.OneOf_Kind) -> Vela_Remote_V1_QuestionEvent {
        .with {
            $0.kind = kind
            $0.serverTimeMs = Int64((now().timeIntervalSince1970 * 1_000).rounded())
        }
    }
}
