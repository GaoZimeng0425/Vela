import Foundation

/// Anthropic Messages API 适配器(也覆盖 Anthropic 兼容端点,如 z.ai/bigmodel 的 /api/anthropic)。
/// 流式事件序列:message_start → content_block_start/delta(text_delta | input_json_delta)/stop → message_delta(stop_reason) → message_stop
public struct AnthropicClient: LLMClient {
    public let name: String
    private let baseURL: URL      // 形如 https://api.anthropic.com,末尾追加 /v1/messages
    private let apiKey: String
    private let apiVersion: String

    public init(
        name: String = "anthropic",
        baseURL: URL = URL(string: "https://api.anthropic.com")!,
        apiKey: String,
        apiVersion: String = "2023-06-01"
    ) {
        self.name = name
        self.baseURL = baseURL
        self.apiKey = apiKey
        self.apiVersion = apiVersion
    }

    public func stream(_ request: LLMRequest) -> AsyncThrowingStream<StreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let body = try Self.requestBody(request)
                    let url = baseURL.hasDirectoryPath
                        ? baseURL.appendingPathComponent("v1/messages")
                        : URL(string: baseURL.absoluteString + "/v1/messages")!
                    // 兼容端点(z.ai/bigmodel)未逐字核实接受哪种鉴权头,双发最稳
                    let bytes = try await HTTP.postJSON(
                        url: url,
                        headers: [
                            "x-api-key": apiKey,
                            "authorization": "Bearer \(apiKey)",
                            "anthropic-version": apiVersion,
                        ],
                        body: body,
                        clientName: name
                    )

                    var indexToToolId: [Int: String] = [:]
                    var inputTokens: Int?
                    var sawMessageDone = false

                    for try await payload in SSE.dataPayloads(bytes) {
                        guard let obj = SSE.jsonObject(payload) else { continue }
                        switch obj["type"] as? String {
                        case "message_start":
                            if let message = obj["message"] as? [String: Any],
                               let usage = message["usage"] as? [String: Any] {
                                inputTokens = usage["input_tokens"] as? Int
                            }

                        case "content_block_start":
                            let index = obj["index"] as? Int ?? 0
                            guard let block = obj["content_block"] as? [String: Any],
                                  let type = block["type"] as? String else { continue }
                            if type == "tool_use" {
                                let id = block["id"] as? String ?? "tool-\(index)"
                                let toolName = block["name"] as? String ?? ""
                                indexToToolId[index] = id
                                continuation.yield(.toolCallStart(id: id, name: toolName))
                            }

                        case "content_block_delta":
                            let index = obj["index"] as? Int ?? 0
                            guard let delta = obj["delta"] as? [String: Any],
                                  let type = delta["type"] as? String else { continue }
                            if type == "text_delta", let text = delta["text"] as? String, !text.isEmpty {
                                continuation.yield(.textDelta(text))
                            } else if type == "input_json_delta",
                                      let fragment = delta["partial_json"] as? String,
                                      !fragment.isEmpty,
                                      let toolId = indexToToolId[index] {
                                continuation.yield(.toolCallDelta(id: toolId, jsonFragment: fragment))
                            }

                        case "message_delta":
                            guard let delta = obj["delta"] as? [String: Any] else { continue }
                            let raw = delta["stop_reason"] as? String
                            let usageObj = obj["usage"] as? [String: Any]
                            // message_delta.usage 为累计值;input_tokens 通常只在 message_start 出现
                            let usage = TokenUsage(
                                inputTokens: inputTokens ?? (usageObj?["input_tokens"] as? Int),
                                outputTokens: usageObj?["output_tokens"] as? Int
                            )
                            let reason: StopReason
                            switch raw {
                            case "end_turn": reason = .endTurn
                            case "tool_use": reason = .toolUse
                            case "max_tokens": reason = .maxTokens
                            default: reason = .other(raw ?? "unknown")
                            }
                            sawMessageDone = true
                            continuation.yield(.messageDone(stopReason: reason, usage: usage))

                        default:
                            break  // message_start / content_block_stop / message_stop / ping
                        }
                    }
                    if !sawMessageDone {
                        continuation.yield(.messageDone(stopReason: .other("stream-ended"), usage: nil))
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

    static func requestBody(_ request: LLMRequest) throws -> Data {
        var wireMessages: [[String: Any]] = []

        func appendUserBlocks(_ blocks: [[String: Any]]) {
            if let last = wireMessages.last,
               last["role"] as? String == "user",
               let prevBlocks = last["content"] as? [[String: Any]] {
                wireMessages[wireMessages.count - 1]["content"] = prevBlocks + blocks
            } else {
                wireMessages.append(["role": "user", "content": blocks])
            }
        }

        for message in request.messages {
            switch message.role {
            case .system:
                break  // system 单独走顶层字段
            case .user, .tool:
                var blocks: [[String: Any]] = []
                for block in message.blocks {
                    switch block {
                    case .text(let text):
                        blocks.append(["type": "text", "text": text])
                    case .image(let image):
                        blocks.append([
                            "type": "image",
                            "source": [
                                "type": "base64",
                                "media_type": image.mediaType,
                                "data": image.data.base64EncodedString(),
                            ],
                        ])
                    case .toolResult(let id, _, let content, let isError):
                        blocks.append([
                            "type": "tool_result",
                            "tool_use_id": id,
                            "content": content,
                            "is_error": isError,
                        ])
                    case .toolCall:
                        break
                    }
                }
                if !blocks.isEmpty { appendUserBlocks(blocks) }

            case .assistant:
                var blocks: [[String: Any]] = []
                for block in message.blocks {
                    switch block {
                    case .text(let text):
                        blocks.append(["type": "text", "text": text])
                    case .toolCall(let id, let name, let argumentsJSON):
                        blocks.append([
                            "type": "tool_use",
                            "id": id,
                            "name": name,
                            "input": SSE.parseJSONObject(argumentsJSON),
                        ])
                    default:
                        break
                    }
                }
                if !blocks.isEmpty {
                    wireMessages.append(["role": "assistant", "content": blocks])
                }
            }
        }

        var body: [String: Any] = [
            "model": request.model,
            "max_tokens": request.maxTokens,
            "messages": wireMessages,
            "stream": true,
        ]
        if let system = request.system { body["system"] = system }
        if !request.tools.isEmpty {
            body["tools"] = request.tools.map { tool -> [String: Any] in
                [
                    "name": tool.name,
                    "description": tool.description,
                    "input_schema": SSE.parseJSONObject(tool.parametersJSON),
                ]
            }
        }
        if let temperature = request.temperature { body["temperature"] = temperature }
        return try JSONSerialization.data(withJSONObject: body)
    }
}
