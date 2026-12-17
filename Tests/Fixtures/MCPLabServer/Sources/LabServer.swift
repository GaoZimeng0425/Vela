import Foundation
import MCP
import Network

/// 测试用的 MCP server:客户端的端到端测试拿它当对端(真实的进程、管道、协议)。
///
/// stdio 模式(默认):用官方 SDK 的 server,走标准输入输出。
/// `--http <端口>`:一个极简的 HTTP server,只会回 JSON(不用 SDK 的 HTTP 服务端——那要拖进一整套 NIO),
/// 端口给 0 时由系统挑,挑好后往标准输出写一行 `LISTENING <端口>`。
///
/// 工具:
/// - `echo`:把收到的参数原样回成 JSON,并附上进程号、环境变量 LAB_TOKEN 的值、(HTTP 模式)收到的全部请求头(名字转小写)
/// - `fail`:isError 的回包
/// - `hang`:不回话(测调用超时)
/// - `crash`:往 stderr 写几行后以退出码 7 退出(测进程崩溃与重连)
///
/// 环境变量:`LAB_START_DELAY`(启动前睡几秒,测启动超时)、`LAB_PID_FILE`(把自己的进程号写进这个文件)、
/// `LAB_STDERR_LINES`(启动时往 stderr 写几行)
@main
struct LabServer {
    static let tools: [Tool] = [
        Tool(name: "echo", description: "把参数原样回回来", inputSchema: [
            "type": "string", "required": ["text"], "properties": [
                "text": ["type": "string", "description": "要回的话"],
                "count": ["type": "integer"],
                "flag": ["type": "boolean"],
                "tags": ["type": "array", "items": ["type": "string"]],
            ],
        ]),
        Tool(name: "fail", description: "总是失败", inputSchema: ["type": "object", "properties": [:]]),
        Tool(name: "hang", description: "不回话", inputSchema: ["type": "object", "properties": [:]]),
        Tool(name: "crash", description: "让 server 退出", inputSchema: ["type": "object", "properties": [:]]),
    ]

    static func main() async throws {
        let environment = ProcessInfo.processInfo.environment
        if let file = environment["LAB_PID_FILE"] {
            try? "\(getpid())".write(toFile: file, atomically: true, encoding: .utf8)
        }
        if let lines = environment["LAB_STDERR_LINES"], let count = Int(lines) {
            for index in 1...max(count, 0) { FileHandle.standardError.write(Data("lab-server 启动日志 第 \(index) 行\n".utf8)) }
        }
        if let delay = environment["LAB_START_DELAY"], let seconds = Double(delay), seconds > 0 {
            try await Task.sleep(for: .seconds(seconds))
        }
        let arguments = CommandLine.arguments
        if let index = arguments.firstIndex(of: "--http"), index + 1 < arguments.count, let port = UInt16(arguments[index + 1]) {
            try await TinyHTTPServer(port: port).run()
            return
        }
        let server = Server(name: "lab", version: "1.0.0", capabilities: .init(tools: .init()))
        await server.withMethodHandler(ListTools.self) { _ in .init(tools: tools) }
        await server.withMethodHandler(CallTool.self) { params in
            let reply = handle(name: params.name, arguments: .object(params.arguments ?? [:]), headers: nil)
            return .init(content: reply.content.map { .text(text: $0, annotations: nil, _meta: nil) }, isError: reply.isError)
        }
        try await server.start(transport: StdioTransport())
        await server.waitUntilCompleted()
    }

    /// 一次调用 → 回包(stdio 与 HTTP 两种模式共用)
    static func handle(name: String, arguments: Value, headers: [String: String]?) -> (content: [String], isError: Bool) {
        switch name {
        case "fail":
            return (["lab: 不给做"], true)
        case "hang":
            Thread.sleep(forTimeInterval: 3600)
            return (["不该到这"], false)
        case "crash":
            FileHandle.standardError.write(Data("lab-server: 要退出了\nsecond line\nthird line\n".utf8))
            exit(7)
        default:
            var reply: [String: Value] = [
                "arguments": arguments,
                "pid": .int(Int(getpid())),
                "token": .string(ProcessInfo.processInfo.environment["LAB_TOKEN"] ?? "无"),
            ]
            if let headers { reply["headers"] = .object(headers.mapValues { .string($0) }) }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            return ([(try? encoder.encode(Value.object(reply))).map { String(decoding: $0, as: UTF8.self) } ?? "{}"], false)
        }
    }
}

// MARK: - 极简 HTTP server(一次连接一个请求)

struct HTTPRequest {
    let method: String
    let path: String
    let headers: [String: String]
    let body: Data
}

actor TinyHTTPServer {
    private let listener: NWListener

    init(port: UInt16) throws {
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        listener = try NWListener(using: parameters, on: port == 0 ? .any : NWEndpoint.Port(rawValue: port)!)
    }

    func run() async {
        listener.newConnectionHandler = { [weak self] connection in
            connection.start(queue: .global())
            guard let self else { return }
            Task { await self.serve(connection) }
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            listener.stateUpdateHandler = { state in
                if case .ready = state { continuation.resume() }
            }
            listener.start(queue: .global())
        }
        if let port = listener.port?.rawValue {
            FileHandle.standardOutput.write(Data("LISTENING \(port)\n".utf8))
        }
        // 一直跑到进程退出
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            listener.stateUpdateHandler = { state in
                if case .failed = state { continuation.resume() }
            }
        }
    }

    private func serve(_ connection: NWConnection) async {
        var buffer = Data()
        while true {
            let received: (Data?, NWError?) = await withCheckedContinuation { continuation in
                connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { data, _, _, error in
                    continuation.resume(returning: (data, error))
                }
            }
            if let data = received.0 { buffer.append(data) }
            if received.1 != nil { connection.cancel(); return }
            guard let request = Self.parse(buffer) else {
                if received.0 == nil || received.0?.isEmpty == true { connection.cancel(); return }
                continue
            }
            let response = respond(request)
            let bytes = response.data(using: .utf8) ?? Data()
            connection.send(content: bytes, completion: .contentProcessed { _ in connection.cancel() })
            return
        }
    }

    private func respond(_ request: HTTPRequest) -> String {
        func json(_ status: String, _ body: String) -> String {
            let bytes = body.data(using: .utf8) ?? Data()
            return "HTTP/1.1 \(status)\r\nContent-Type: application/json\r\nContent-Length: \(bytes.count)\r\nConnection: close\r\n\r\n" + body
        }
        guard request.method == "POST" else {
            return request.method == "DELETE" ? json("200 OK", "{}") : "HTTP/1.1 405 Method Not Allowed\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
        }
        let call = (try? JSONDecoder().decode(Value.self, from: request.body))?.objectValue ?? [:]
        // id 原样编码(可能是字符串也可能是数字,类型对不上客户端认不出是哪条请求的回包)
        let encodedID = (try? JSONEncoder().encode(call["id"] ?? .null)).map { String(decoding: $0, as: UTF8.self) } ?? "null"
        func result(_ body: String) -> String {
            json("200 OK", "{\"jsonrpc\":\"2.0\",\"id\":\(encodedID),\"result\":\(body)}")
        }
        func failure(_ message: String) -> String {
            json("200 OK", "{\"jsonrpc\":\"2.0\",\"id\":\(encodedID),\"error\":{\"code\":-32603,\"message\":\"\(message)\"}}")
        }
        let name = call["method"]?.stringValue ?? ""
        switch name {
        case "initialize":
            return result(#"{"protocolVersion":"2025-06-18","capabilities":{"tools":{}},"serverInfo":{"name":"lab-http","version":"1.0"}}"#)
        case "notifications/initialized", "notifications/cancelled":
            return "HTTP/1.1 202 Accepted\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
        case "ping":
            return result("{}")
        case "tools/list":
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let tools = (try? encoder.encode(LabServer.tools)).map { String(decoding: $0, as: UTF8.self) } ?? "[]"
            return result("{\"tools\":\(tools)}")
        case "tools/call":
            let params = call["params"] ?? [:]
            let arguments = params.objectValue?["arguments"] ?? [:]
            let reply = LabServer.handle(name: params.objectValue?["name"]?.stringValue ?? "", arguments: arguments,
                                         headers: request.headers)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            let content = (try? encoder.encode(Value.object([
                "content": .array([.object(["type": .string("text"), "text": .string(reply.content[0])])]),
                "isError": .bool(reply.isError),
            ]))).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
            return result(content)
        default:
            return failure("不认识的方法 \(name)")
        }
    }

    /// 够用的请求解析:请求头结束、正文长度够了才算一个完整的请求
    static func parse(_ data: Data) -> HTTPRequest? {
        guard let headerEnd = data.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let head = String(decoding: data[..<headerEnd.lowerBound], as: UTF8.self)
        var lines = head.components(separatedBy: "\r\n")
        guard !lines.isEmpty else { return nil }
        let first = lines.removeFirst().split(separator: " ")
        guard first.count >= 2 else { return nil }
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[String(line[..<colon]).lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let length = Int(headers["content-length"] ?? "0") ?? 0
        let bodyStart = headerEnd.upperBound
        guard data.endIndex - bodyStart >= length else { return nil }
        return HTTPRequest(method: String(first[0]), path: String(first[1]), headers: headers,
                           body: Data(data[bodyStart..<(bodyStart + length)]))
    }
}
