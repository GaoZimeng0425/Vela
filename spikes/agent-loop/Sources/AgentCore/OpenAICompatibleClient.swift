import Foundation

/// OpenAI 兼容 chat/completions 适配器(OpenAI 官方 / GLM(bigmodel.cn、z.ai)/ DeepSeek / OpenRouter 等)。
/// 流式 tool_calls 按增量拼接:首片带 id+name,后续片只有 function.arguments 分片,按 index 关联。
public struct OpenAICompatibleClient: LLMClient {
    public let name: String
    private let baseURL: URL      // 形如 https://api.openai.com/v1,末尾追加 /chat/completions
    private let apiKey: String
    private let extraHeaders: [String: String]
    /// GLM 特有:不开则流式下工具调用被整段缓冲后一次下发;非 GLM 端点必须保持 false(未知字段会被 OpenAI 拒)
    private let toolStream: Bool

    public init(
        name: String = "openai-compatible",
        baseURL: URL,
        apiKey: String,
        extraHeaders: [String: String] = [:],
        toolStream: Bool = false
    ) {
        self.name = name
        self.baseURL = baseURL
        self.apiKey = apiKey
        self.extraHeaders = extraHeaders
        self.toolStream = toolStream
    }

    public func stream(_ request: LLMRequest) -> AsyncThrowingStream<StreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let body = try Self.requestBody(request, toolStream: toolStream)
                    let url = baseURL.hasDirectoryPath
                        ? baseURL.appendingPathComponent("chat/completions")
                        : URL(string: baseURL.absoluteString + "/chat/completions")!
                    var headers = ["authorization": "Bearer \(apiKey)"]
                    for (k, v) in extraHeaders { headers[k] = v }
                    let bytes = try await HTTP.postJSON(url: url, headers: headers, body: body, clientName: name)

                    var indexToToolId: [Int: String] = [:]
                    var lastUsage: TokenUsage?
                    var sawMessageDone = false

                    for try await payload in SSE.dataPayloads(bytes) {
                        if payload == "[DONE]" { break }
                        guard let obj = SSE.jsonObject(payload) else { continue }

                        if let usageObj = obj["usage"] as? [String: Any] {
                            lastUsage = TokenUsage(
                                inputTokens: usageObj["prompt_tokens"] as? Int,
                                outputTokens: usageObj["completion_tokens"] as? Int
                            )
                        }

                        guard let choices = obj["choices"] as? [[String: Any]],
                              let first = choices.first else { continue }

                        if let delta = first["delta"] as? [String: Any] {
                            if let content = delta["content"] as? String, !content.isEmpty {
                                continuation.yield(.textDelta(content))
                            }
                            // GLM 特有:思考文本走 reasoning_content 分片
                            if let reasoning = delta["reasoning_content"] as? String, !reasoning.isEmpty {
                                continuation.yield(.thinkingDelta(reasoning))
                            }
                            if let toolCalls = delta["tool_calls"] as? [[String: Any]] {
                                for tc in toolCalls {
                                    let index = tc["index"] as? Int ?? 0
                                    let fn = tc["function"] as? [String: Any] ?? [:]
                                    if let id = tc["id"] as? String, !id.isEmpty {
                                        indexToToolId[index] = id
                                        continuation.yield(.toolCallStart(id: id, name: fn["name"] as? String ?? ""))
                                    }
                                    if let fragment = fn["arguments"] as? String, !fragment.isEmpty {
                                        let id = indexToToolId[index] ?? "tool-\(index)"
                                        continuation.yield(.toolCallDelta(id: id, jsonFragment: fragment))
                                    }
                                }
                            }
                        }

                        if let raw = first["finish_reason"] as? String {
                            let reason: StopReason
                            switch raw {
                            case "tool_calls", "function_call": reason = .toolUse
                            case "stop": reason = .endTurn
                            case "length": reason = .maxTokens
                            default: reason = .other(raw)
                            }
                            sawMessageDone = true
                            continuation.yield(.messageDone(stopReason: reason, usage: lastUsage))
                        }
                    }
                    if !sawMessageDone {
                        continuation.yield(.messageDone(stopReason: .other("stream-ended"), usage: lastUsage))
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    // MARK: - 请求体组装(内部可见,便于测试断言)

    static func requestBody(_ request: LLMRequest, toolStream: Bool = false) throws -> Data {
        var wireMessages: [[String: Any]] = []

        for message in request.messages {
            switch message.role {
            case .system:
                wireMessages.append(["role": "system", "content": message.textOnly])

            case .user, .tool:
                // 文本与图片混合 → content parts;纯文本保持 string(兼容性最好)
                let hasImage = message.blocks.contains { if case .image = $0 { return true } else { return false } }
                let texts = message.blocks.compactMap { block -> String? in
                    if case .text(let t) = block { return t } else { return nil }
                }

                for block in message.blocks {
                    if case .toolResult(let id, _, let content, let isError) = block {
                        wireMessages.append([
                            "role": "tool",
                            "tool_call_id": id,
                            "content": isError ? "(error) \(content)" : content,
                        ])
                    }
                }

                if hasImage {
                    var parts: [[String: Any]] = []
                    if !texts.isEmpty {
                        parts.append(["type": "text", "text": texts.joined(separator: "\n")])
                    }
                    for block in message.blocks {
                        if case .image(let image) = block {
                            parts.append([
                                "type": "image_url",
                                "image_url": ["url": "data:\(image.mediaType);base64,\(image.data.base64EncodedString())"],
                            ])
                        }
                    }
                    wireMessages.append(["role": "user", "content": parts])
                } else if !texts.isEmpty {
                    wireMessages.append(["role": "user", "content": texts.joined(separator: "\n")])
                }

            case .assistant:
                var wire: [String: Any] = ["role": "assistant"]
                let text = message_blocks_text(message.blocks)
                wire["content"] = text.isEmpty ? NSNull() : text
                let toolCalls = message.blocks.compactMap { block -> [String: Any]? in
                    if case .toolCall(let id, let name, let argumentsJSON) = block {
                        return [
                            "id": id,
                            "type": "function",
                            "function": ["name": name, "arguments": argumentsJSON],
                        ]
                    }
                    return nil
                }
                if !toolCalls.isEmpty { wire["tool_calls"] = toolCalls }
                wireMessages.append(wire)
            }
        }

        var body: [String: Any] = [
            "model": request.model,
            "messages": wireMessages,
            "stream": true,
            "stream_options": ["include_usage": true],
            "max_tokens": request.maxTokens,
        ]
        if toolStream { body["tool_stream"] = true }  // GLM:流式分片下发工具调用
        if !request.tools.isEmpty {
            body["tools"] = request.tools.map { tool -> [String: Any] in
                [
                    "type": "function",
                    "function": [
                        "name": tool.name,
                        "description": tool.description,
                        "parameters": SSE.parseJSONObject(tool.parametersJSON),
                    ],
                ]
            }
            body["tool_choice"] = "auto"
        }
        if let temperature = request.temperature { body["temperature"] = temperature }
        return try JSONSerialization.data(withJSONObject: body)
    }
}

private func message_blocks_text(_ blocks: [ContentBlock]) -> String {
    blocks.compactMap { block -> String? in
        if case .text(let t) = block { return t }
        return nil
    }.joined()
}
