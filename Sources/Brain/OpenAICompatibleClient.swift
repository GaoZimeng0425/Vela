import Foundation
import AgentCore

/// OpenAI 兼容 chat/completions 客户端(ADR-0004;GLM 等端点通用)。
///
/// 只做「中立会话 ↔ 线上协议」翻译,不含任何提示词/业务策略:
/// - `.user` / `.observation` → role:user(观察带图时为 content 数组)
/// - `.assistant` → role:assistant + tool_calls(arguments 由 JSONEncoder 编码,转义正确)
/// - `.toolResult` → role:tool(带 tool_call_id)
/// 模型路由:请求里有图 → `visionModel`,否则 `model`。
public struct OpenAICompatibleClient: LanguageModel {
    /// 一次 HTTP 往返(注入点:真实现 URLSession,单测喂固定响应)。
    public typealias Transporting = @Sendable (_ request: URLRequest) async throws -> (Data, HTTPURLResponse)

    public struct Config: Sendable {
        public let apiKey: String
        public var model: String = "glm-5.3"
        /// 有图时改用的模型(nil = 始终用 `model`)
        public var visionModel: String? = "glm-5.3-flash"
        public var baseURL: URL
        public var timeout: TimeInterval = 60
        public var temperature: Double = 0.2
        public var maxTokens: Int = 2048

        public init(apiKey: String, baseURL: URL = URL(string: "https://open.bigmodel.cn/api/paas/v4/chat/completions")!) {
            self.apiKey = apiKey
            self.baseURL = baseURL
        }
    }

    private let config: Config
    private let transport: Transporting

    public init(config: Config, transport: @escaping Transporting = Self.urlSessionTransport) {
        self.config = config
        self.transport = transport
    }

    public func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    continuation.yield(.done(try await send(request)))
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    // MARK: - 往返

    private func send(_ request: ModelRequest) async throws -> AssistantMessage {
        let urlRequest = try buildRequest(request)
        // 传输失败/非 2xx 重试一次(网络抖动不该夭折多步任务);取消绝不重试
        let data: Data
        do {
            data = try await call(urlRequest)
        } catch where !(error is CancellationError) && !Task.isCancelled {
            data = try await call(urlRequest)
        }
        guard let message = Self.parse(data) else {
            let tail = Self.contentText(of: data).map { "(正文尾 60 字:\(String($0.suffix(60))))" } ?? "(无正文)"
            throw ModelError.badResponse("既无文本也无工具调用 \(tail)")
        }
        return message
    }

    private func call(_ request: URLRequest) async throws -> Data {
        let (data, response): (Data, HTTPURLResponse)
        do {
            (data, response) = try await transport(request)
        } catch let error as CancellationError {
            throw error
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            throw ModelError.transportFailed(error.localizedDescription)
        }
        guard (200..<300).contains(response.statusCode) else {
            throw ModelError.http(response.statusCode, String(decoding: data, as: UTF8.self))
        }
        return data
    }

    // MARK: - 请求构造(内部可见,单测直测)

    func buildRequest(_ request: ModelRequest) throws -> URLRequest {
        var urlRequest = URLRequest(url: config.baseURL)
        urlRequest.httpMethod = "POST"
        urlRequest.timeoutInterval = config.timeout
        urlRequest.setValue("Bearer \(config.apiKey)", forHTTPHeaderField: "Authorization")
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")

        var body: [String: Any] = [
            "model": model(for: request),
            "messages": Self.messages(system: request.system, items: request.items),
            "temperature": config.temperature,
            "max_tokens": config.maxTokens,
        ]
        if !request.tools.isEmpty { body["tools"] = Self.toolsArray(request.tools) }
        urlRequest.httpBody = try JSONSerialization.data(withJSONObject: body)
        return urlRequest
    }

    private func model(for request: ModelRequest) -> String {
        let hasImage = request.items.contains {
            if case .observation(let o) = $0 { return o.imageJPEG != nil }
            return false
        }
        return hasImage ? (config.visionModel ?? config.model) : config.model
    }

    static func messages(system: String, items: [ConversationItem]) -> [[String: Any]] {
        var messages: [[String: Any]] = [["role": "system", "content": system]]
        for item in items {
            switch item {
            case .user(let text):
                messages.append(["role": "user", "content": text])
            case .observation(let observation):
                messages.append(userMessage(text: observation.text, jpeg: observation.imageJPEG))
            case .assistant(let reply):
                messages.append(assistantMessage(reply))
            case .toolResult(let callID, let name, let result):
                messages.append([
                    "role": "tool",
                    "tool_call_id": callID,
                    "content": "工具 \(name) 执行\(result.ok ? "成功" : "失败"):\(result.detail)",
                ])
            }
        }
        return messages
    }

    /// user 消息:有图 → content 数组(image_url + text);无图 → 纯文本。
    static func userMessage(text: String, jpeg: Data?) -> [String: Any] {
        guard let jpeg else { return ["role": "user", "content": text] }
        return [
            "role": "user",
            "content": [
                ["type": "image_url", "image_url": ["url": "data:image/jpeg;base64," + jpeg.base64EncodedString()]],
                ["type": "text", "text": text],
            ],
        ]
    }

    static func assistantMessage(_ reply: AssistantMessage) -> [String: Any] {
        var message: [String: Any] = [
            "role": "assistant",
            "content": reply.text.isEmpty ? NSNull() : reply.text,
        ]
        if !reply.calls.isEmpty {
            message["tool_calls"] = reply.calls.map { call -> [String: Any] in
                [
                    "id": call.id,
                    "type": "function",
                    "function": ["name": call.name, "arguments": call.arguments.encoded()],
                ]
            }
        }
        return message
    }

    /// [ToolSpec] → OpenAI 风格 tools 数组。
    static func toolsArray(_ specs: [ToolSpec]) -> [[String: Any]] {
        specs.map { spec in
            var properties: [String: Any] = [:]
            for p in spec.parameters {
                properties[p.name] = ["type": p.type, "description": p.description]
            }
            return [
                "type": "function",
                "function": [
                    "name": spec.name,
                    "description": spec.description,
                    "parameters": [
                        "type": "object",
                        "properties": properties,
                        "required": spec.parameters.filter(\.required).map(\.name),
                    ] as [String: Any],
                ] as [String: Any],
            ]
        }
    }

    // MARK: - 响应解析(静态:单测直测)

    /// `choices[0].message` → 回复;既无文本也无调用 → nil(调用方报错)。
    static func parse(_ data: Data) -> AssistantMessage? {
        guard let message = firstMessage(data) else { return nil }
        let text = message["content"] as? String ?? ""
        let calls = (message["tool_calls"] as? [[String: Any]] ?? []).compactMap { raw -> ToolCall? in
            guard let function = raw["function"] as? [String: Any],
                  let name = function["name"] as? String else { return nil }
            let arguments = (function["arguments"] as? String).flatMap(JSONValue.parse) ?? .object([:])
            return ToolCall(id: raw["id"] as? String ?? "", name: name, arguments: arguments)
        }
        guard !text.isEmpty || !calls.isEmpty else { return nil }
        return AssistantMessage(text: text, calls: calls)
    }

    /// 取 `choices[0].message.content`(诊断用)。
    static func contentText(of data: Data) -> String? {
        firstMessage(data)?["content"] as? String
    }

    private static func firstMessage(_ data: Data) -> [String: Any]? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = obj["choices"] as? [[String: Any]]
        else { return nil }
        return choices.first?["message"] as? [String: Any]
    }

    /// URLSession 真传输。
    @Sendable public static func urlSessionTransport(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw ModelError.transportFailed("非 HTTP 响应")
        }
        return (data, http)
    }
}
