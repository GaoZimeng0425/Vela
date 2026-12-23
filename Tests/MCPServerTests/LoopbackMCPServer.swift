import Foundation
import Network

/// 本机回环上的假 MCP server(Streamable HTTP):记下收到的每个请求,可以在指定的那一步回重定向或 401。
/// 一条连接只答一个请求;长连接流(GET)一直开着,到 `stop()` 才关
final class LoopbackMCPServer: @unchecked Sendable {
    /// 客户端会发请求的三步
    enum Step: String, Sendable, CaseIterable { case handshake = "initialize", call = "tools/call", stream = "GET" }

    struct Redirect: Sendable {
        let step: Step
        let status: Int
        let location: String
    }

    /// 在这一步回 401;scheme 是 WWW-Authenticate 的内容
    struct Challenge: Sendable {
        let step: Step
        let scheme: String
    }

    /// 调工具的回包走哪条路:POST 的回包是 JSON、POST 的回包是事件流、从长连接流里推下来;cut 是不回话就断开
    enum CallRoute: Sendable { case json, postStream, getStream, cut }

    private let listener: NWListener
    private let redirect: Redirect?
    private let challenge: Challenge?
    private let route: CallRoute
    private let lock = NSLock()
    private var log: [LoopbackRequest] = []
    private var streams: [NWConnection] = []

    private init(listener: NWListener, redirect: Redirect?, challenge: Challenge?, route: CallRoute) {
        self.listener = listener
        self.redirect = redirect
        self.challenge = challenge
        self.route = route
    }

    static func start(redirect: Redirect? = nil, challenge: Challenge? = nil, route: CallRoute = .json) async throws -> LoopbackMCPServer {
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        let listener = try NWListener(using: parameters, on: .any)
        let server = LoopbackMCPServer(listener: listener, redirect: redirect, challenge: challenge, route: route)
        server.listener.newConnectionHandler = { connection in
            connection.start(queue: .global())
            server.receive(connection, buffer: Data())
        }
        let states = AsyncStream<Bool> { continuation in
            server.listener.stateUpdateHandler = { state in
                switch state {
                case .ready: continuation.yield(true); continuation.finish()
                case .failed, .cancelled: continuation.yield(false); continuation.finish()
                default: break
                }
            }
        }
        server.listener.start(queue: .global())
        for await ready in states where ready { return server }
        throw URLError(.cannotConnectToHost)
    }

    func stop() {
        listener.newConnectionHandler = nil
        listener.cancel()
        lock.withLock { streams }.forEach { $0.cancel() }
    }

    var origin: String { "http://127.0.0.1:\(listener.port?.rawValue ?? 0)" }
    var requests: [LoopbackRequest] { lock.withLock { log } }
    func requests(_ step: Step) -> [LoopbackRequest] { requests.filter { $0.step == step } }
    /// 还开着的长连接流有几条
    var openStreams: Int { lock.withLock { streams.count } }

    // MARK: 收与回

    private func receive(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, isComplete, error in
            let buffer = buffer + (data ?? Data())
            if let request = LoopbackRequest(parsing: buffer) {
                self.answer(request, on: connection)
            } else if isComplete || error != nil {
                connection.cancel()
            } else {
                self.receive(connection, buffer: buffer)
            }
        }
    }

    private func answer(_ request: LoopbackRequest, on connection: NWConnection) {
        lock.withLock { log.append(request) }
        if let redirect, redirect.step == request.step {
            return finish(connection, "\(redirect.status) Moved", headers: ["Location: \(redirect.location)"])
        }
        if let challenge, challenge.step == request.step {
            return finish(connection, "401 Unauthorized", headers: ["WWW-Authenticate: \(challenge.scheme)"])
        }
        let id = request.rpcID
        switch request.rpcMethod {
        case "initialize":
            finish(connection, "200 OK", headers: ["Content-Type: application/json", "Mcp-Session-Id: lab-session"], body: Self.result(id, #"""
            {"protocolVersion":"2025-06-18","capabilities":{"tools":{}},"serverInfo":{"name":"loopback","version":"1.0"}}
            """#))
        case "tools/list":
            finish(connection, "200 OK", headers: ["Content-Type: application/json"],
                   body: Self.result(id, #"{"tools":[{"name":"echo","inputSchema":{"type":"object","properties":{}}}]}"#))
        case "tools/call":
            let reply = Self.result(id, #"{"content":[{"type":"text","text":"echo 回话"}]}"#)
            switch route {
            case .json: finish(connection, "200 OK", headers: ["Content-Type: application/json"], body: reply)
            case .cut: connection.cancel()
            case .postStream: finish(connection, "200 OK", headers: ["Content-Type: text/event-stream"], body: "data: \(reply)\n\n")
            case .getStream:
                finish(connection, "202 Accepted")
                lock.withLock { streams }.forEach { $0.send(content: Data("data: \(reply)\n\n".utf8), completion: .idempotent) }
            }
        case nil where request.method == "GET":
            let head = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n"
            connection.send(content: Data(head.utf8), completion: .idempotent)
            lock.withLock { streams.append(connection) }
            // 客户端那头关了,这一收就有结果:从「还开着的」里划掉
            connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { _, _, _, _ in
                self.lock.withLock { self.streams.removeAll { $0 === connection } }
            }
        default:
            finish(connection, "202 Accepted")
        }
    }

    private func finish(_ connection: NWConnection, _ status: String, headers: [String] = [], body: String = "") {
        let lines = ["HTTP/1.1 \(status)"] + headers + ["Content-Length: \(body.utf8.count)", "Connection: close", "", ""]
        connection.send(content: Data((lines.joined(separator: "\r\n") + body).utf8), completion: .contentProcessed { _ in connection.cancel() })
    }

    private static func result(_ id: String, _ body: String) -> String { #"{"jsonrpc":"2.0","id":\#(id),"result":\#(body)}"# }
}

/// 假 server 收到的一个请求。只认带 Content-Length 的正文:分块传来的正文按没有正文算
struct LoopbackRequest: Sendable {
    let method: String
    let path: String
    /// 名字转小写
    let headers: [String: String]
    /// JSON-RPC 的方法名与 id(id 是 JSON 原文);没有正文的为 nil / null
    let rpcMethod: String?
    let rpcID: String

    var step: LoopbackMCPServer.Step? { LoopbackMCPServer.Step(rawValue: rpcMethod ?? method) }

    /// 请求还没收全返回 nil
    init?(parsing data: Data) {
        guard let end = data.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        var lines = String(decoding: data[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        let first = lines.removeFirst().split(separator: " ").map(String.init)
        guard first.count >= 2 else { return nil }
        headers = Dictionary(lines.compactMap { line in
            line.firstIndex(of: ":").map {
                (line[..<$0].lowercased(), line[line.index(after: $0)...].trimmingCharacters(in: .whitespaces))
            }
        }, uniquingKeysWith: { $1 })
        let body = data[end.upperBound...]
        guard body.count >= Int(headers["content-length"] ?? "") ?? 0 else { return nil }
        method = first[0]
        path = first[1]
        let message = (try? JSONSerialization.jsonObject(with: Data(body))) as? [String: Any]
        rpcMethod = message?["method"] as? String
        rpcID = (message?["id"]).flatMap { try? JSONSerialization.data(withJSONObject: $0, options: .fragmentsAllowed) }
            .map { String(decoding: $0, as: UTF8.self) } ?? "null"
    }
}
