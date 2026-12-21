import Foundation
import GRPCCore
import GRPCProtobuf
import RemoteBridgeProto

/// 流收尾时记下的错(只认第一笔):转发端走完后以它收尾,而不是当成「流正常结束」——
/// 对话流不以 OK 收尾,客户端把正常结束当终态、不再重开。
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

/// 在途流的收尾通道(锁保护):账只在主线程动,收尾用的续体与错是 Sendable 的——
/// 停机从任何线程都能同步收尾(RemoteServer.stop() 先逐个 shutdown 再关监听,中间不能 await)
private final class OpenStreamClosers: @unchecked Sendable {
    private let lock = NSLock()
    private var closers: [UUID: (continuation: AsyncStream<Vela_Remote_V1_ConversationEvent>.Continuation,
                                 failure: RemoteStreamFailure)] = [:]

    func add(id: UUID, continuation: AsyncStream<Vela_Remote_V1_ConversationEvent>.Continuation,
             failure: RemoteStreamFailure) {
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

/// 契约的对话服务(ADR-0036 第 3.2 节):消息列表、草稿、发送与停止。数据源由组装根适配
/// (``RemoteConversationSource``);每条 Open 流自己一份「已下发」的账,增量与取页都是纯函数
/// (``RemoteConversationDelta``、``RemoteConversationPages``)。
/// 全机一份:每个监听地址各起一个服务端,注册的是同一个实例——去重表与流注册表不分会。
/// 停机经 ``RemoteServiceLifecycle``:先让在途的流以 `UNAVAILABLE`(stream_cancelled)收尾,再关监听。
@MainActor
public final class RemoteConversationService: Vela_Remote_V1_ConversationService.SimpleServiceProtocol, RemoteServiceLifecycle {
    /// limit 的缺省与上限(契约:0 = 默认 50,超过 500 按 500)
    nonisolated public static let defaultLimit = 50
    nonisolated public static let maxLimit = 500
    /// 同一个 client_request_id 的去重窗口(契约:10 分钟)
    nonisolated public static let dedupWindow: TimeInterval = 600

    private let source: any RemoteConversationSource
    /// 「现在」的注入口(去重的 10 分钟窗口按它对;测试拨表)
    private let now: @Sendable () -> Date

    /// 全机一份的去重表:client_request_id → (文字, 时刻)
    private var sentRequests: [String: (text: String, at: Date)] = [:]
    /// 在途的流(多台手机各开各的):账与续体在主线程上广播用,收尾通道给停机用
    private var streams: [OpenStream] = []
    private let closers = OpenStreamClosers()

    /// 一条在途的流:它的账、事件流(转发端迭代)与续体(广播端喂)、收尾的错
    private struct OpenStream {
        let id: UUID
        var ledger: RemoteConversationLedger
        let events: AsyncStream<Vela_Remote_V1_ConversationEvent>
        let continuation: AsyncStream<Vela_Remote_V1_ConversationEvent>.Continuation
        let failure: RemoteStreamFailure
    }

    public init(source: any RemoteConversationSource, now: @escaping @Sendable () -> Date = Date.init) {
        self.source = source
        self.now = now
    }

    // MARK: - Open

    public func open(
        request: Vela_Remote_V1_OpenConversationRequest,
        response: RPCWriter<Vela_Remote_V1_ConversationEvent>,
        context: ServerContext
    ) async throws {
        let limit = Self.clampLimit(request.limit)
        // 打开时先记一次代,再算整份:算出来时代变了(刚换了一场对话)→ 以 conversation_switched 收尾,客户端重开
        let generationAtOpen = source.snapshot().generation
        let current = source.snapshot()
        guard current.generation == generationAtOpen else {
            throw remoteRejection(.conversationSwitched, detail: "对话刚换了,请重开")
        }
        let page = RemoteConversationPages.snapshotPage(limit: limit, rows: current.rows, blockStarts: current.blockStarts)
        var snapshot = Vela_Remote_V1_ConversationSnapshot()
        RemoteConversationDelta.fill(&snapshot, from: current)
        snapshot.rows = page.rows
        snapshot.more = page.more
        let ledger = RemoteConversationLedger(
            rows: page.rows, draft: current.draft, running: current.running,
            permissionMode: current.permissionMode, effort: current.effort, generation: current.generation)

        let stream = registerStream(ledger: ledger)
        defer { unregisterStream(id: stream.id) }

        // 转发在非隔离上下文里跑:写响应与迭代事件流不需要主线程,主线程只管广播(见 broadcast)
        try await Self.relay(
            response, first: .with { $0.snapshot = snapshot }, events: stream.events,
            context: context, finish: { stream.continuation.finish() }, failure: stream.failure)
    }

    /// 把事件流转发给流式响应,直到事件流走完或 RPC 被取消;两条出路都结束事件流。
    /// 客户端断开、服务端停机都经取消回调报告(gRPC 不取消处理任务)。
    /// 到这里流已走完:被取消的以 stream_cancelled 收尾,换对话的以记账里的错收尾;不以 OK 收尾
    nonisolated private static func relay(
        _ response: RPCWriter<Vela_Remote_V1_ConversationEvent>,
        first: Vela_Remote_V1_ConversationEvent,
        events: AsyncStream<Vela_Remote_V1_ConversationEvent>,
        context: ServerContext,
        finish: @escaping @Sendable () -> Void,
        failure: RemoteStreamFailure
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
        throw remoteRejection(.streamCancelled, detail: "对话流意外结束,请重开")
    }

    /// 首份之后的增量:算新的整份,按每条流的账对出事件喂进流里(数据源已合并到下一拍)
    private func broadcast() {
        let current = source.snapshot()
        for index in streams.indices {
            let stream = streams[index]
            switch RemoteConversationDelta.delta(from: stream.ledger, to: current) {
            case .switched:
                stream.failure.fail(remoteRejection(.conversationSwitched, detail: "换了一场对话,请重开"))
                stream.continuation.finish()
            case .replace(let snapshot):
                stream.continuation.yield(.with { $0.snapshot = snapshot })
                streams[index].ledger.adopt(current)
            case .events(let events):
                for event in events { stream.continuation.yield(event) }
                streams[index].ledger.adopt(current)
            }
        }
    }

    // MARK: - History

    public func history(
        request: Vela_Remote_V1_HistoryRequest,
        context: ServerContext
    ) async throws -> Vela_Remote_V1_HistoryReply {
        let limit = Self.clampLimit(request.limit)
        let current = source.snapshot()
        guard current.generation == request.generation,
              let page = RemoteConversationPages.page(
                before: request.beforeID, limit: limit, rows: current.rows, blockStarts: current.blockStarts) else {
            throw remoteRejection(.cursorExpired, detail: "手里的列表过期了(代对不上或行号不在),请重开对话流")
        }
        // 翻出去的行记进在途流的账(History 是一元调用,分不清是哪条流的;多台手机各翻各的,都记上无害——
        // 没翻的手机不持有这些行,相关的增量它按客户端的规矩忽略)
        for index in streams.indices { streams[index].ledger.recordHistory(page.rows) }
        return .with { $0.rows = page.rows; $0.more = page.more }
    }

    // MARK: - Send

    public func send(
        request: Vela_Remote_V1_SendRequest,
        context: ServerContext
    ) async throws -> Vela_Remote_V1_SendReply {
        let text = request.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !request.clientRequestID.isEmpty else {
            throw remoteRejection(.badRequest, detail: "话与编号都不能为空")
        }
        let at = now()
        // 过期的先清掉(同一个编号过了窗口可以再来)
        sentRequests = sentRequests.filter { at.timeIntervalSince($0.value.at) < Self.dedupWindow }
        if let seen = sentRequests[request.clientRequestID] {
            guard seen.text == text else {
                throw remoteRejection(.badRequest, detail: "同一个编号配了不同的话,像是客户端的 bug,不执行")
            }
            return Vela_Remote_V1_SendReply()  // 已收下过:不再执行,回同一个空回复
        }
        sentRequests[request.clientRequestID] = (text, at)
        source.send(text: text)
        return Vela_Remote_V1_SendReply()
    }

    // MARK: - Stop

    public func stop(
        request: Vela_Remote_V1_StopRequest,
        context: ServerContext
    ) async throws -> Vela_Remote_V1_StopReply {
        source.stop()  // 等于 Mac 上按 Esc;没在跑也无妨(幂等)
        return Vela_Remote_V1_StopReply()
    }

    // MARK: - 停机与流的登记

    /// 停机:让所有在途的流以 `UNAVAILABLE`(stream_cancelled)收尾,客户端重开。
    /// 非隔离、同步(RemoteServer.stop() 逐个收尾后立刻关监听);续体与错都在锁保护的收尾通道里。幂等
    nonisolated public func shutdown() {
        closers.failAllAndFinish(remoteRejection(.streamCancelled, detail: "服务端停机,请重连"))
    }

    /// 登记一条流;这是第一条时订阅数据源
    private func registerStream(ledger: RemoteConversationLedger) -> OpenStream {
        let (events, continuation) = AsyncStream.makeStream(of: Vela_Remote_V1_ConversationEvent.self, bufferingPolicy: .unbounded)
        let stream = OpenStream(
            id: UUID(), ledger: ledger, events: events, continuation: continuation,
            failure: RemoteStreamFailure())
        closers.add(id: stream.id, continuation: continuation, failure: stream.failure)
        // 没流打开时不订阅数据源:没有手机连着时一次计算都不做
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

    /// limit:0 = 默认 50,超过 500 按 500(纯函数,不占主线程)
    nonisolated static func clampLimit(_ limit: Int32) -> Int {
        limit <= 0 ? defaultLimit : min(Int(limit), maxLimit)
    }
}
