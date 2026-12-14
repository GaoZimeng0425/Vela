import EventCore
import Foundation
import Network

/// Webhook 入口(ADR-0024 4.10 第 3 条;事件源,ADR-0015 第 1 条):本地 HTTP 监听 + 验签,过了就发 `webhook.<名>`。
///
/// 安全(2026-12-14 拍板):
/// - 只绑 127.0.0.1(本机进程才连得上;没有绑局域网的开关),端口取入口配置(默认 47800);
/// - 每个 webhook 一把密钥,HMAC-SHA256 签正文,签名不对的请求不产生事件、不写日志库;
/// - 正文上限 1 MiB、请求头上限 16 KiB、同时至多 8 个连接、一个请求 10 秒内读不完就断;
/// - 来源由 hub 按入口 id(`webhook`)盖章,请求里写什么都改不了;正文对主 Agent 是资料,不是指令。
/// 回包:收下 202、之前收过(同一投递号)200、事件日志没收下 503(对方可重发),检查不过按 WebhookRequest 的状态码。
final class WebhookSource: @unchecked Sendable {
    static let maxConnections = 8
    static let readTimeout: DispatchTimeInterval = .seconds(10)

    private let queue = DispatchQueue(label: "vela.webhook")
    private let deliver: @Sendable (SourceEvent) async -> IntakeOutcome
    private let now: @Sendable () -> Date
    // 以下只在 queue 上读写
    private var webhooks: [String: WebhookTrigger] = [:]
    private var listener: NWListener?
    private var connections: [ObjectIdentifier: NWConnection] = [:]

    /// deliver:交给 hub(组装根传 `{ await hub.submit($0, from: TriggerConfig.webhookEntry) }`)
    init(now: @escaping @Sendable () -> Date = Date.init, deliver: @escaping @Sendable (SourceEvent) async -> IntakeOutcome) {
        self.now = now
        self.deliver = deliver
    }

    /// 换 webhook 清单(入口配置变了);进行中的请求按它开始时的那份验
    func update(_ webhooks: [WebhookTrigger]) {
        let table = Dictionary(webhooks.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        queue.sync { self.webhooks = table }
    }

    /// 开始监听 127.0.0.1:port(0 = 由系统挑,测试用);返回实际端口。已在监听的先停掉。
    /// 不在主线程上调(内部 queue.sync)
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

    /// 停止监听,断开进行中的连接
    func stop() {
        queue.sync {
            listener?.cancel()
            listener = nil
            for connection in connections.values { connection.cancel() }
            connections = [:]
        }
    }

    // MARK: - 连接(都在 queue 上)

    private func accept(_ connection: NWConnection) {
        guard connections.count < Self.maxConnections else {
            connection.start(queue: queue)
            reply(WebhookResponse.busy, on: connection)
            return
        }
        connections[ObjectIdentifier(connection)] = connection
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection else { return }
            switch state {
            case .failed, .cancelled: connections[ObjectIdentifier(connection)] = nil
            default: break
            }
        }
        connection.start(queue: queue)
        let timeout = DispatchWorkItem { [weak self, weak connection] in
            guard let self, let connection else { return }
            reply(WebhookResponse(status: 408, message: "请求在时限内没读完"), on: connection)
        }
        queue.asyncAfter(deadline: .now() + Self.readTimeout, execute: timeout)
        readHead(connection, buffer: Data(), timeout: timeout)
    }

    private func readHead(_ connection: NWConnection, buffer: Data, timeout: DispatchWorkItem) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, complete, error in
            guard let self else { return }
            var buffer = buffer
            if let data { buffer.append(data) }
            guard let end = WebhookRequest.headerEnd(in: buffer) else {
                if buffer.count > WebhookRequest.maxHeaderBytes {
                    return finish(WebhookResponse(status: 431, message: "请求头超过 16 KiB"), connection, timeout)
                }
                if complete || error != nil { return finish(nil, connection, timeout) }
                return readHead(connection, buffer: buffer, timeout: timeout)
            }
            guard end <= WebhookRequest.maxHeaderBytes else {
                return finish(WebhookResponse(status: 431, message: "请求头超过 16 KiB"), connection, timeout)
            }
            let prepared = WebhookRequest.parseHead(buffer.prefix(end))
                .flatMap { WebhookRequest.prepare($0, webhooks: webhooks) }
            switch prepared {
            case .failure(let response):
                finish(response, connection, timeout)
            case .success(let request):
                let body = buffer.dropFirst(end)
                if request.expectsContinue, body.isEmpty, request.bodyLength > 0 {
                    connection.send(content: WebhookResponse.continueBody.bytes, completion: .contentProcessed { _ in })
                }
                readBody(connection, request, body: Data(body), timeout: timeout)
            }
        }
    }

    private func readBody(_ connection: NWConnection, _ request: WebhookRequest.Prepared, body: Data, timeout: DispatchWorkItem) {
        guard body.count < request.bodyLength else {
            return handOver(connection, request, body: body.prefix(request.bodyLength), timeout: timeout)
        }
        connection.receive(minimumIncompleteLength: 1, maximumLength: request.bodyLength - body.count) { [weak self] data, _, complete, error in
            guard let self else { return }
            var body = body
            if let data { body.append(data) }
            if body.count < request.bodyLength, complete || error != nil {
                return finish(WebhookResponse(status: 400, message: "正文比 Content-Length 短"), connection, timeout)
            }
            readBody(connection, request, body: body, timeout: timeout)
        }
    }

    /// 验签,过了交给 hub,按结果回包
    private func handOver(_ connection: NWConnection, _ request: WebhookRequest.Prepared, body: Data, timeout: DispatchWorkItem) {
        timeout.cancel()
        switch WebhookRequest.event(request, body: Data(body), now: now()) {
        case .failure(let response):
            finish(response, connection, nil)
        case .success(let event):
            let deliver = deliver
            Task { [weak self] in
                let response = switch await deliver(event) {
                case .recorded: WebhookResponse.accepted
                case .duplicate: WebhookResponse.duplicate
                case .refused: WebhookResponse.unavailable
                }
                self?.queue.async { self?.finish(response, connection, nil) }
            }
        }
    }

    /// 回包(有的话)并关连接
    private func finish(_ response: WebhookResponse?, _ connection: NWConnection, _ timeout: DispatchWorkItem?) {
        timeout?.cancel()
        guard let response else {
            connection.cancel()
            return
        }
        reply(response, on: connection)
    }

    private func reply(_ response: WebhookResponse, on connection: NWConnection) {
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
