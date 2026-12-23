import Foundation
import Network

/// 本机回环上的极简 HTTP 服务:一条连接答一个请求,收到的每个请求都记着。答什么由 answer 定
final class LoopbackHTTP: @unchecked Sendable {
    struct Request: Sendable {
        let method: String
        /// 不带查询参数
        let path: String
        let query: [String: String]
        /// 名字转小写
        let headers: [String: String]
        let body: Data
        /// 收到的原文(请求行、请求头、正文):查令牌有没有跟过来
        let text: String

        var form: [String: String] { Self.pairs(String(decoding: body, as: UTF8.self)) }
        var json: [String: Any] { (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:] }
        var bearer: String? {
            headers["authorization"].flatMap { $0.hasPrefix("Bearer ") ? String($0.dropFirst("Bearer ".count)) : nil }
        }

        static func pairs(_ text: String) -> [String: String] {
            var parts = URLComponents()
            parts.percentEncodedQuery = text
            return Dictionary((parts.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { $1 })
        }

        /// 还没收全返回 nil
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
            body = Data(data[end.upperBound...])
            guard body.count >= Int(headers["content-length"] ?? "") ?? 0 else { return nil }
            method = first[0]
            let target = first[1].split(separator: "?", maxSplits: 1).map(String.init)
            path = target.first ?? "/"
            query = target.count > 1 ? Self.pairs(target[1]) : [:]
            text = String(decoding: data, as: UTF8.self)
        }
    }

    struct Response: Sendable {
        var status = 200
        var headers: [String: String] = [:]
        var body = ""

        static func json(_ object: Any, status: Int = 200) -> Response {
            let data = try? JSONSerialization.data(withJSONObject: object, options: .sortedKeys)
            return Response(status: status, headers: ["Content-Type": "application/json"], body: String(decoding: data ?? Data(), as: UTF8.self))
        }
    }

    private let listener: NWListener
    private let lock = NSLock()
    private var log: [Request] = []
    private var answer: @Sendable (Request) -> Response = { _ in Response(status: 404) }

    private init(listener: NWListener) { self.listener = listener }

    static func start() async throws -> LoopbackHTTP {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: parameters)
        let server = LoopbackHTTP(listener: listener)
        listener.newConnectionHandler = { connection in
            connection.start(queue: .global())
            server.receive(connection, buffer: Data())
        }
        let states = AsyncStream<Bool> { continuation in
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready: continuation.yield(true); continuation.finish()
                case .failed, .cancelled: continuation.yield(false); continuation.finish()
                default: break
                }
            }
        }
        listener.start(queue: .global())
        for await ready in states where ready { return server }
        throw URLError(.cannotConnectToHost)
    }

    func answering(_ answer: @escaping @Sendable (Request) -> Response) { lock.withLock { self.answer = answer } }

    func stop() {
        listener.newConnectionHandler = nil
        listener.cancel()
    }

    var port: UInt16 { listener.port?.rawValue ?? 0 }
    var origin: String { "http://127.0.0.1:\(port)" }
    var requests: [Request] { lock.withLock { log } }
    func requests(_ path: String) -> [Request] { requests.filter { $0.path == path } }
    func requests(_ method: String, _ path: String) -> [Request] { requests.filter { $0.method == method && $0.path == path } }

    private func receive(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, isComplete, error in
            let buffer = buffer + (data ?? Data())
            if let request = Request(parsing: buffer) {
                let answer = self.lock.withLock {
                    self.log.append(request)
                    return self.answer
                }
                self.finish(connection, answer(request))
            } else if isComplete || error != nil {
                connection.cancel()
            } else {
                self.receive(connection, buffer: buffer)
            }
        }
    }

    private func finish(_ connection: NWConnection, _ response: Response) {
        let lines = ["HTTP/1.1 \(response.status) X"] + response.headers.map { "\($0.key): \($0.value)" }
            + ["Content-Length: \(response.body.utf8.count)", "Connection: close", "", ""]
        connection.send(content: Data((lines.joined(separator: "\r\n") + response.body).utf8),
                        completion: .contentProcessed { _ in connection.cancel() })
    }
}
