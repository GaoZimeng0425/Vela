import Foundation
import Network

/// 本机 HTTP 入口共用的那一层(插件设计 a.2):监听 127.0.0.1、读请求头与正文、时限与名额、回包。
/// 一个请求收不收、变成什么,由各入口的 `Router` 说(Webhook:`WebhookSource`;插件:`PluginEventSource`)。
///
/// 上限:请求头 16 KiB、连接名额见 `Slots`、一个请求 10 秒内读不完回 408;交给 hub 后迟迟没结果回 503。
/// 「挂着等」的请求(`Route.hold`)不占连接名额、不归读超时管,由它自己的时限收尾,同一个 key 只挂一条。
final class LocalHTTPIntake: @unchecked Sendable {
    static let maxConnections = 8
    /// 交给 hub、hub 还没回的请求至多几条(含已按交付时限回过 503 的)
    static let maxPendingHandOvers = 8

    /// 连接名额。还没认出是谁的连接同一池;认出来的(`Body.owner`)从那一池里出来,按各自的名额计
    struct Slots: Sendable {
        /// 没认出的至多几条
        let unidentified: Int
        /// 过了这么久还没认出就回 408
        let identifyTimeout: TimeInterval
        /// 认出来的每个至多几条
        let perOwner: Int
    }

    /// 看完请求头决定怎么办
    enum Route: Sendable {
        case reply(WebhookResponse)
        case read(Body)
        case hold(Hold)
    }

    /// 要读正文:读满 `length` 字节后调 `then`
    struct Body: Sendable {
        let length: Int
        /// 对方在等「100 Continue」才发正文
        let expectsContinue: Bool
        /// 认出来是谁的请求;nil = 认不出,或这个入口不分
        var owner: String?
        let then: @Sendable (Data) -> Action
    }

    /// 正文读完之后
    enum Action: Sendable {
        case reply(WebhookResponse)
        /// 要等事件库:占一个「交出未回」的名额,按交付时限兜底
        /// `lane`:这一类另按 `perLane` 限,一个发送方堵着不占掉别人的名额
        case handOver(@Sendable () async -> WebhookResponse, lane: String? = nil)
    }

    /// 挂着等:`work` 出结果就回它;到 `limit` 回 `expired`;对方断开、`release`、`stop` 时取消 `work`。
    /// 不管哪样结束,`ended` 调一次,且在回包发出之前
    struct Hold: Sendable {
        let key: String
        let limit: TimeInterval
        let expired: WebhookResponse
        let work: @Sendable () async -> WebhookResponse
        let ended: @Sendable () -> Void
    }

    /// 在队列上同步调:里面只做检查,不做重活
    typealias Router = @Sendable (WebhookHead) -> Route

    private let queue: DispatchQueue
    private let readTimeout: TimeInterval
    private let handOverTimeout: TimeInterval
    private let slots: Slots
    // 以下只在 queue 上读写
    private var router: Router?
    private var listener: NWListener?
    private var exchanges: [ObjectIdentifier: Exchange] = [:]
    private var held: [String: Exchange] = [:]
    private var pendingHandOvers = 0
    private var pendingByLane: [String: Int] = [:]
    private let maxPending: Int
    private let perLane: Int

    /// readTimeout:一个请求多少秒内要读完;handOverTimeout:交给 hub 后最多等多久(测试调小)
    /// slots 不给 = 不分是谁,同时至多 `maxConnections` 个
    init(label: String, readTimeout: TimeInterval, handOverTimeout: TimeInterval, slots: Slots? = nil,
         maxPending: Int = LocalHTTPIntake.maxPendingHandOvers, perLane: Int = LocalHTTPIntake.maxPendingHandOvers) {
        self.maxPending = maxPending
        self.perLane = perLane
        self.slots = slots ?? Slots(unidentified: Self.maxConnections, identifyTimeout: readTimeout, perOwner: 0)
        queue = DispatchQueue(label: label)
        self.readTimeout = readTimeout
        self.handOverTimeout = handOverTimeout
    }

    deinit {
        listener?.cancel()
        for exchange in exchanges.values { exchange.connection.cancel() }
        for exchange in held.values { exchange.close(nil, force: true) }
    }

    /// 在队列上跑一段(改入口自己那份路由表用)。内部 queue.sync:不可在主线程上调,也不可在 `Router` 里调
    func onQueue<Value>(_ body: () -> Value) -> Value {
        queue.sync(execute: body)
    }

    /// 这个 key 现在有没有挂着的请求。只在 `Router` 里调(已经在队列上)
    func isHolding(_ key: String) -> Bool {
        held[key] != nil
    }

    /// 断开挂着的那条(没有就什么也不做)。内部 queue.sync
    func release(_ key: String) {
        queue.sync { held[key]?.close(nil, force: true) }
    }

    /// 开始监听 127.0.0.1:port(0 = 由系统挑);返回实际端口。已在监听的先停掉。
    /// 端口被占等失败抛错,不自动换端口。内部 queue.sync:不可在主线程上调
    /// `onFailed`:就绪之后监听又出错(在本队列上调一次);不给 = 不管
    func start(port: UInt16, router: @escaping Router,
               onFailed: (@Sendable () -> Void)? = nil) async throws -> UInt16 {
        stop()
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: port) ?? .any)
        parameters.allowLocalEndpointReuse = true
        let listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
        let ready = ReadyOnce()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<UInt16, Error>) in
                ready.set(continuation)
                listener.stateUpdateHandler = { state in
                    switch state {
                    case .ready: ready.finish(.success(listener.port?.rawValue ?? 0))
                    case .failed(let error):
                        if !ready.finish(.failure(error)) { onFailed?() }
                    case .cancelled: ready.finish(.failure(CancellationError()))
                    default: break
                    }
                }
                queue.sync {
                    self.router = router
                    self.listener = listener
                }
                listener.start(queue: queue)
            }
        } onCancel: {
            listener.cancel()
        }
    }

    /// 停止监听,断开进行中的连接(已交 hub 的、挂着的也断)。内部 queue.sync:不可在主线程上调
    func stop() {
        queue.sync {
            listener?.cancel()
            listener = nil
            router = nil
            for exchange in Array(exchanges.values) + Array(held.values) { exchange.close(nil, force: true) }
            exchanges = [:]
            held = [:]
        }
    }

    // MARK: - 连接(都在 queue 上)

    private func accept(_ connection: NWConnection) {
        let exchange = Exchange(connection)
        connection.start(queue: queue)
        guard exchanges.values.count(where: { $0.owner == nil }) < slots.unidentified else {
            exchange.close(WebhookResponse.busy)
            return
        }
        let key = ObjectIdentifier(exchange)
        exchanges[key] = exchange
        connection.stateUpdateHandler = { [weak self, weak exchange] state in
            switch state {
            case .failed, .cancelled:
                self?.exchanges[key] = nil
                if exchange?.isHeld == true { exchange?.close(nil, force: true) }
            default: break
            }
        }
        let late = WebhookResponse(status: 408, message: "请求在时限内没读完")
        queue.asyncAfter(deadline: .now() + readTimeout) { [weak exchange] in
            exchange?.close(late)
        }
        if slots.identifyTimeout < readTimeout {
            queue.asyncAfter(deadline: .now() + slots.identifyTimeout) { [weak exchange] in
                if exchange?.owner == nil { exchange?.close(late) }
            }
        }
        readHead(exchange, buffer: Data())
    }

    private func readHead(_ exchange: Exchange, buffer: Data) {
        guard !exchange.closed else { return }
        exchange.connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, complete, error in
            guard let self, !exchange.closed else { return }
            var buffer = buffer
            if let data { buffer.append(data) }
            let tooLarge = WebhookResponse(status: 431, message: "请求头超过 16 KiB")
            guard let end = WebhookRequest.headerEnd(in: buffer) else {
                if buffer.count > WebhookRequest.maxHeaderBytes { return exchange.close(tooLarge) }
                if complete || error != nil { return exchange.close(nil) }
                return readHead(exchange, buffer: buffer)
            }
            guard end <= WebhookRequest.maxHeaderBytes else { return exchange.close(tooLarge) }
            switch WebhookRequest.parseHead(buffer.prefix(end)) {
            case .failure(let response): exchange.close(response)
            case .success(let head): dispatch(exchange, head, rest: Data(buffer.dropFirst(end)))
            }
        }
    }

    private func dispatch(_ exchange: Exchange, _ head: WebhookHead, rest: Data) {
        guard let router else { return exchange.close(nil) }
        switch router(head) {
        case .reply(let response):
            exchange.close(response)
        case .read(let body):
            if let owner = body.owner {
                guard exchanges.values.count(where: { $0.owner == owner }) < slots.perOwner else {
                    return exchange.close(.busy)
                }
                exchange.owner = owner
            }
            if body.expectsContinue, rest.isEmpty, body.length > 0 {
                exchange.connection.send(content: WebhookResponse.continueBody.bytes, completion: .contentProcessed { _ in })
            }
            readBody(exchange, body, received: rest)
        case .hold(let hold):
            self.hold(exchange, hold)
        }
    }

    private func readBody(_ exchange: Exchange, _ body: Body, received: Data) {
        guard !exchange.closed else { return }
        guard received.count < body.length else { return finish(exchange, body.then(Data(received.prefix(body.length)))) }
        exchange.connection.receive(minimumIncompleteLength: 1, maximumLength: body.length - received.count) { [weak self] data, _, complete, error in
            guard let self, !exchange.closed else { return }
            var received = received
            if let data { received.append(data) }
            if received.count < body.length, complete || error != nil {
                return exchange.close(WebhookResponse(status: 400, message: "正文比 Content-Length 短"))
            }
            readBody(exchange, body, received: received)
        }
    }

    /// 交出去之后读超时不再管它,改由 hub 的结果、交付时限(503)或 stop 结束
    private func finish(_ exchange: Exchange, _ action: Action) {
        guard !exchange.closed else { return }
        switch action {
        case .reply(let response):
            exchange.close(response)
        case .handOver(let deliver, let lane):
            // 交付时限到了回过 503 的请求,hub 那边可能还没回:这类交出未回的攒到上限就不再交,直接 503
            if let lane, pendingByLane[lane, default: 0] >= perLane {
                return exchange.close(WebhookResponse(status: 503, message: "你发来的还没处理完,稍后重发",
                                                      retryAfter: WebhookResponse.retrySeconds))
            }
            guard pendingHandOvers < maxPending else {
                return exchange.close(WebhookResponse(status: 503, message: "事件日志积压了没回话的请求,稍后重发",
                                                      retryAfter: WebhookResponse.retrySeconds))
            }
            pendingHandOvers += 1
            if let lane { pendingByLane[lane, default: 0] += 1 }
            exchange.handedOver = true
            // hub 迟迟不回(卡住)也不能一直占着连接名额:到时回 503
            queue.asyncAfter(deadline: .now() + handOverTimeout) { [weak exchange] in
                exchange?.close(WebhookResponse(status: 503, message: "事件日志迟迟没回话,稍后重发",
                                                retryAfter: WebhookResponse.retrySeconds), force: true)
            }
            Task { [weak self, queue] in
                let response = await deliver()
                queue.async {
                    self?.pendingHandOvers -= 1
                    if let lane { self?.pendingByLane[lane]? -= 1 }
                    exchange.close(response, force: true)
                }
            }
        }
    }

    // MARK: - 挂着等

    private func hold(_ exchange: Exchange, _ hold: Hold) {
        exchanges[ObjectIdentifier(exchange)] = nil
        held[hold.key]?.close(nil, force: true)
        held[hold.key] = exchange
        exchange.handedOver = true
        exchange.isHeld = true
        let work = Task { [queue] in
            let response = await hold.work()
            queue.async { exchange.close(response, force: true) }
        }
        exchange.onClose = { [weak self, weak exchange] in
            work.cancel()
            if let self, held[hold.key] === exchange { held[hold.key] = nil }
            hold.ended()
        }
        queue.asyncAfter(deadline: .now() + hold.limit) { [weak exchange] in
            exchange?.close(hold.expired, force: true)
        }
        watch(exchange)
    }

    /// 挂着的时候一直留着一个读:对方断开时读当场回来,往断开的连接上写却照样报写出去了
    private func watch(_ exchange: Exchange) {
        exchange.connection.receive(minimumIncompleteLength: 1, maximumLength: 1024) { [weak self] _, _, complete, error in
            guard let self, !exchange.closed else { return }
            if complete || error != nil { return exchange.close(nil, force: true) }
            watch(exchange)
        }
    }
}

/// 一个连接上的一次请求:结束(回过包或断开)后读与超时都不再动它。
/// 可变状态只在入口的 queue 上读写(hub 的结果也经 queue.async 回来),所以标 @unchecked Sendable
private final class Exchange: @unchecked Sendable {
    let connection: NWConnection
    private(set) var closed = false
    /// 已经交给 hub 或挂着等:读超时不再回 408
    var handedOver = false
    var isHeld = false
    var owner: String?
    var onClose: (() -> Void)?

    init(_ connection: NWConnection) {
        self.connection = connection
    }

    /// 回包(有的话)并关连接;只生效一次。已交 hub 的只有 force 能结束:hub 的结果、交付时限、stop
    func close(_ response: WebhookResponse?, force: Bool = false) {
        guard !closed, force || !handedOver else { return }
        closed = true
        onClose?()
        onClose = nil
        guard let response else {
            connection.cancel()
            return
        }
        let connection = connection
        connection.send(content: response.bytes, isComplete: true, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }
}

/// start 里等监听就绪:就绪、失败、取消谁先到谁恢复,只恢复一次
private final class ReadyOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<UInt16, Error>?
    private var result: Result<UInt16, Error>?

    func set(_ continuation: CheckedContinuation<UInt16, Error>) {
        let early = lock.withLock { () -> Result<UInt16, Error>? in
            if let result { return result }
            self.continuation = continuation
            return nil
        }
        if let early { continuation.resume(with: early) }
    }

    /// 是头一个结果返回 true
    @discardableResult
    func finish(_ outcome: Result<UInt16, Error>) -> Bool {
        let (first, pending) = lock.withLock { () -> (Bool, CheckedContinuation<UInt16, Error>?) in
            guard result == nil else { return (false, nil) }
            result = outcome
            defer { continuation = nil }
            return (true, continuation)
        }
        pending?.resume(with: outcome)
        return first
    }
}
