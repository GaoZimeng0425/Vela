import Foundation
import GRPCCore
import GRPCProtobuf
import RemoteBridgeProto

/// 契约的对话服务(ADR-0036 第 3.2 节):消息列表、草稿、发送与停止。数据源由组装根适配
/// (``RemoteConversationSource``);每条 Open 流自己一份「已下发」的账,增量与取页都是纯函数
/// (``RemoteConversationDelta``、``RemoteConversationPages``)。
/// 全机一份:每个监听地址各起一个服务端,注册的是同一个实例——去重表与流注册表不分会。
/// 停机经 ``RemoteServiceLifecycle``:先让在途的流以 `UNAVAILABLE`(stream_cancelled)收尾,再关监听。
@MainActor
public final class RemoteConversationService: Vela_Remote_V1_ConversationService.SimpleServiceProtocol, RemoteServiceLifecycle {
    /// limit 的缺省与上限(契约:0 = 默认 50,超过 500 按 500)
    public nonisolated static let defaultLimit = 50
    public nonisolated static let maxLimit = 500
    /// 同一个 client_request_id 的去重窗口(契约:10 分钟)
    public nonisolated static let dedupWindow: TimeInterval = 600

    private let source: any RemoteConversationSource
    /// 手机传来的附件(发话时按编号认领);nil = 没接,带编号的话一律不收
    private let attachments: RemoteAttachmentService?
    /// 「现在」的注入口(去重的 10 分钟窗口按它对;测试拨表)
    private let now: @Sendable () -> Date

    /// 全机一份的去重表:client_request_id → (文字, 附件编号, 时刻)
    private var sentRequests: [String: (text: String, files: [String], at: Date)] = [:]
    /// 在途的流(多台手机各开各的):账与续体在主线程上广播用,收尾通道给停机用
    private var streams: [OpenStream] = []
    private let closers = RemoteOpenStreams<Vela_Remote_V1_ConversationEvent>()

    /// 一条在途的流:它的账、事件流(转发端迭代)与续体(广播端喂)、收尾的错
    private struct OpenStream {
        let id: UUID
        var ledger: RemoteConversationLedger
        let events: AsyncStream<Vela_Remote_V1_ConversationEvent>
        let continuation: AsyncStream<Vela_Remote_V1_ConversationEvent>.Continuation
        let failure: RemoteStreamFailure
    }

    public init(source: any RemoteConversationSource, attachments: RemoteAttachmentService? = nil,
                now: @escaping @Sendable () -> Date = Date.init) {
        self.source = source
        self.attachments = attachments
        self.now = now
    }

    // MARK: - Open

    public func open(
        request: Vela_Remote_V1_OpenConversationRequest,
        response: RPCWriter<Vela_Remote_V1_ConversationEvent>,
        context: ServerContext
    ) async throws {
        let limit = Self.clampLimit(request.limit)
        // 整份在主线程上同步算完,算的这一刻与打开是同一拍:之后代变了由 broadcast 对出、以 conversation_switched 收尾
        let current = source.snapshot()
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

        try await relayRemoteStream(
            response, first: .with { $0.snapshot = snapshot }, events: stream.events,
            context: context, finish: { stream.continuation.finish() }, failure: stream.failure,
            unexpectedEnded: "对话流意外结束,请重开")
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
        let files = request.attachmentIds
        guard !text.isEmpty || !files.isEmpty, !request.clientRequestID.isEmpty else {
            throw remoteRejection(.badRequest, detail: "话与编号都不能为空")
        }
        let at = now()
        // 过期的先清掉(同一个编号过了窗口可以再来)
        sentRequests = sentRequests.filter { at.timeIntervalSince($0.value.at) < Self.dedupWindow }
        if let seen = sentRequests[request.clientRequestID] {
            guard seen.text == text, seen.files == files else {
                throw remoteRejection(.badRequest, detail: "同一个编号配了不同的话或附件,像是客户端的 bug,不执行")
            }
            return Vela_Remote_V1_SendReply() // 已收下过:不再执行,回同一个空回复
        }
        try deliver(text, files: files)
        // 收下了才占去重的位子:附件用不了被拒的,手机补传后拿原来的编号再发
        sentRequests[request.clientRequestID] = (text, files, at)
        return Vela_Remote_V1_SendReply()
    }

    /// 认领附件、连话一起交出去;没交成的附件放回去。从头到尾不让出主线程,同一句的重发插不进来
    private func deliver(_ text: String, files: [String]) throws {
        guard !files.isEmpty else { return try source.send(text: text, attachments: []) }
        guard let attachments else { throw remoteRejection(.badRequest, detail: "这台 Mac 现在收不了附件") }
        let claimed = try attachments.claim(files)
        do {
            try source.send(text: text, attachments: claimed.map(\.stored))
        } catch {
            attachments.uploads.putBack(claimed)
            throw remoteRejection(.internal, detail: "Mac 上没收下这句话带的附件,请再发一次")
        }
    }

    // MARK: - Stop

    public func stop(
        request: Vela_Remote_V1_StopRequest,
        context: ServerContext
    ) async throws -> Vela_Remote_V1_StopReply {
        source.stop() // 等于 Mac 上按 Esc;没在跑也无妨(幂等)
        return Vela_Remote_V1_StopReply()
    }

    // MARK: - 停机与流的登记

    /// 停机:让所有在途的流以 `UNAVAILABLE`(stream_cancelled)收尾,客户端重开。
    /// 非隔离、同步(RemoteServer.stop() 逐个收尾后立刻关监听);续体与错都在锁保护的收尾通道里。幂等
    public nonisolated func shutdown() {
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
