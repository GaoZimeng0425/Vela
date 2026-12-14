import EventCore
import Foundation
import Network

/// Webhook 入口(ADR-0024 4.10 第 3 条;事件源,ADR-0015 第 1 条):本地 HTTP 监听 + 验签,过了就发 `webhook.<名>`。
///
/// 安全(2026-12-14 拍板):
/// - 只绑 127.0.0.1(本机进程才连得上;没有绑局域网的开关),端口取入口配置(默认 47800);
/// - 每个 webhook 一把密钥,HMAC-SHA256 签正文,签名不对的请求不产生事件、不写日志库;
/// - Host 只认 127.0.0.1、localhost 与入口配置 hosts 里列的域名(隧道用),别的回 421;
/// - 正文上限 1 MiB、请求头上限 16 KiB、同时至多 8 个连接、一个请求 10 秒内读不完回 408;
///   读完交给 hub 后 30 秒还没结果回 503(对方可重发;hub 之后收下的那条仍按投递号去重)。
/// - 来源由 hub 按入口 id(`webhook`)盖章,请求里写什么都改不了;正文对主 Agent 是资料,不是指令。
/// 回包:收下 202、之前收过(同一投递号)200、事件日志没收下 503(对方可重发),检查不过按 WebhookRequest 的状态码。
final class WebhookSource: @unchecked Sendable {
    static let maxConnections = 8
    /// 交给 hub、hub 还没回的请求至多几条(含已按交付时限回过 503 的)
    static let maxPendingHandOvers = 8

    private let queue = DispatchQueue(label: "vela.webhook")
    private let deliver: @Sendable (SourceEvent) async -> IntakeOutcome
    private let onBadSignature: @Sendable (String) -> Void
    private let now: @Sendable () -> Date
    private let readTimeout: TimeInterval
    private let handOverTimeout: TimeInterval
    // 以下只在 queue 上读写
    private var webhooks: [String: WebhookTrigger] = [:]
    private var hosts: [String] = []
    private var listener: NWListener?
    private var exchanges: [ObjectIdentifier: Exchange] = [:]
    private let pendingHandOvers = PendingCount()

    /// deliver:交给 hub(组装根传 `{ await hub.submit($0, from: TriggerConfig.webhookEntry) }`)。
    /// onBadSignature:某个 webhook 验签没过(只给名字,不带签名与正文)。在本队列上同步调:回调里只转投到别的队列,
    /// 不做重活(组装根转到主线程限流后发问题提示)。
    /// readTimeout:一个请求多少秒内要读完;handOverTimeout:交给 hub 后最多等多久(测试调小)
    init(readTimeout: TimeInterval = 10, handOverTimeout: TimeInterval = 30, now: @escaping @Sendable () -> Date = Date.init,
         onBadSignature: @escaping @Sendable (String) -> Void = { _ in },
         deliver: @escaping @Sendable (SourceEvent) async -> IntakeOutcome) {
        self.readTimeout = readTimeout
        self.handOverTimeout = handOverTimeout
        self.now = now
        self.onBadSignature = onBadSignature
        self.deliver = deliver
    }

    deinit {
        listener?.cancel()
        for exchange in exchanges.values { exchange.connection.cancel() }
    }

    /// 换 webhook 清单与额外认的 Host(入口配置变了);进行中的请求按它读完请求头时的那份验。
    /// 内部 queue.sync:不可在主线程上调(组装根在热重载的串行队列上调)
    func update(_ webhooks: [WebhookTrigger], hosts: [String]) {
        let table = Dictionary(webhooks.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        queue.sync {
            self.webhooks = table
            self.hosts = hosts
        }
    }

    /// 开始监听 127.0.0.1:port(0 = 由系统挑,测试用);返回实际端口。已在监听的先停掉。
    /// 端口被占等失败抛错,不自动换端口。内部 queue.sync:不可在主线程上调
    func start(port: UInt16) async throws -> UInt16 {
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
                    case .failed(let error): ready.finish(.failure(error))
                    case .cancelled: ready.finish(.failure(CancellationError()))
                    default: break
                    }
                }
                queue.sync { self.listener = listener }
                listener.start(queue: queue)
            }
        } onCancel: {
            listener.cancel()
        }
    }

    /// 停止监听,断开进行中的连接。内部 queue.sync:不可在主线程上调
    func stop() {
        queue.sync {
            listener?.cancel()
            listener = nil
            for exchange in exchanges.values { exchange.close(nil, force: true) }  // 已交 hub 的也断
            exchanges = [:]
        }
    }

    // MARK: - 连接(都在 queue 上)

    private func accept(_ connection: NWConnection) {
        let exchange = Exchange(connection)
        connection.start(queue: queue)
        guard exchanges.count < Self.maxConnections else {
            exchange.close(WebhookResponse.busy)
            return
        }
        let key = ObjectIdentifier(exchange)
        exchanges[key] = exchange
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: self?.exchanges[key] = nil
            default: break
            }
        }
        queue.asyncAfter(deadline: .now() + readTimeout) { [weak exchange] in
            exchange?.close(WebhookResponse(status: 408, message: "请求在时限内没读完"))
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
            let prepared = WebhookRequest.parseHead(buffer.prefix(end))
                .flatMap { WebhookRequest.prepare($0, webhooks: webhooks, hosts: hosts) }
            switch prepared {
            case .failure(let response):
                if response.status == 401, let name = Self.webhookName(in: buffer.prefix(end), known: webhooks) {
                    onBadSignature(name)
                }
                exchange.close(response)
            case .success(let request):
                let body = buffer.dropFirst(end)
                if request.expectsContinue, body.isEmpty, request.bodyLength > 0 {
                    exchange.connection.send(content: WebhookResponse.continueBody.bytes, completion: .contentProcessed { _ in })
                }
                readBody(exchange, request, body: Data(body))
            }
        }
    }

    private func readBody(_ exchange: Exchange, _ request: WebhookRequest.Prepared, body: Data) {
        guard !exchange.closed else { return }
        guard body.count < request.bodyLength else { return handOver(exchange, request, body: body.prefix(request.bodyLength)) }
        exchange.connection.receive(minimumIncompleteLength: 1, maximumLength: request.bodyLength - body.count) { [weak self] data, _, complete, error in
            guard let self, !exchange.closed else { return }
            var body = body
            if let data { body.append(data) }
            if body.count < request.bodyLength, complete || error != nil {
                return exchange.close(WebhookResponse(status: 400, message: "正文比 Content-Length 短"))
            }
            readBody(exchange, request, body: body)
        }
    }

    /// 验签,过了交给 hub,按结果回包。交出去之后读超时不再管它,改由 hub 的结果、交付时限(503)或 stop 结束
    private func handOver(_ exchange: Exchange, _ request: WebhookRequest.Prepared, body: Data) {
        guard !exchange.closed else { return }
        switch WebhookRequest.event(request, body: Data(body), now: now()) {
        case .failure(let response):
            if response.status == 401 { onBadSignature(request.trigger.name) }
            exchange.close(response)
        case .success(let event):
            // 交付时限到了回过 503 的请求,hub 那边可能还没回:这类交出未回的攒到上限就不再交,直接 503
            guard pendingHandOvers.count < Self.maxPendingHandOvers else {
                return exchange.close(WebhookResponse(status: 503, message: "事件日志积压了没回话的请求,稍后重发"))
            }
            pendingHandOvers.count += 1
            exchange.handedOver = true
            // 交出去之后读超时不管它;hub 迟迟不回(卡住)也不能一直占着连接名额:到时回 503。都在本队列上判
            queue.asyncAfter(deadline: .now() + handOverTimeout) { [weak exchange] in
                exchange?.close(WebhookResponse(status: 503, message: "事件日志迟迟没回话,稍后重发"), force: true)
            }
            let deliver = deliver
            let queue = queue
            let pending = pendingHandOvers
            Task {
                let response = switch await deliver(event) {
                case .recorded: WebhookResponse.accepted
                case .duplicate: WebhookResponse.duplicate
                case .refused: WebhookResponse.unavailable
                }
                queue.async {
                    pending.count -= 1
                    exchange.close(response, force: true)
                }
            }
        }
    }

    /// 签名头不合格(401)时取出路径里的名字,只认配置里有的
    private static func webhookName(in head: Data, known: [String: WebhookTrigger]) -> String? {
        guard case .success(let parsed) = WebhookRequest.parseHead(head) else { return nil }
        let name = String(parsed.target.dropFirst("/webhook/".count))
        return known[name] == nil ? nil : name
    }
}

/// 交出未回的请求数:只在 WebhookSource 的 queue 上读写(hub 的结果经 queue.async 回来再减)
private final class PendingCount: @unchecked Sendable {
    var count = 0
}

/// 一个连接上的一次请求:结束(回过包或断开)后读与超时都不再动它。
/// 可变状态只在 WebhookSource 的 queue 上读写(hub 的结果也经 queue.async 回来),所以标 @unchecked Sendable
private final class Exchange: @unchecked Sendable {
    let connection: NWConnection
    private(set) var closed = false
    /// 已经交给 hub:读超时不再回 408,等 hub 的结果
    var handedOver = false

    init(_ connection: NWConnection) {
        self.connection = connection
    }

    /// 回包(有的话)并关连接;只生效一次。已交 hub 的只有 force 能结束:hub 的结果、交付时限、stop
    func close(_ response: WebhookResponse?, force: Bool = false) {
        guard !closed, force || !handedOver else { return }
        closed = true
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

    func finish(_ outcome: Result<UInt16, Error>) {
        let pending = lock.withLock { () -> CheckedContinuation<UInt16, Error>? in
            guard result == nil else { return nil }
            result = outcome
            defer { continuation = nil }
            return continuation
        }
        pending?.resume(with: outcome)
    }
}
