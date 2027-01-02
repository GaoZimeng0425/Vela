import AgentCore
import Foundation

/// 一条回复的流怎么攒。结束原因一律整理成 chat/completions 的写法,往返那段不分协议
protocol ReplyAccumulating {
    var finishReason: String? { get }
    var usage: TokenUsage? { get }
    var endpointError: String? { get }
    /// 消费一个 data 负载,返回本片文字增量(无则空串)
    mutating func consume(_ payload: String) -> String
    /// 汇总;既无文字也无调用为 nil
    func message() -> AssistantMessage?
}

/// Anthropic Messages 格式的请求正文(ADR-0026 第 23 节)。用它只为一件事:工具可以在对话中途加载,前缀缓存不断。
/// 智谱的这个接口 2027-01-02 用 glm-5.4 实测过:加载的工具带 `defer_loading`、结果里放 `tool_reference`,前面的缓存照样命中;
/// 引用了清单里没有的工具报 1210;思考没有签名、或历史里不带思考都收。
enum MessagesWire {
    static let version = "2023-06-01"
    /// 同一场会话的请求靠它落在同一份缓存上;不带时每场 9 次请求有 4 到 7 次整段落空,带上只有第一次(2027-01-02 实测,做法照 ZCode)
    static let sessionHeader = "x-session-id"
    /// 请求里有用到才加载的工具时带的头
    static let deferredToolsBeta = "advanced-tool-use-2025-11-20"

    static func body(_ request: ModelRequest, config: OpenAICompatibleClient.Config, carryReasoning: Bool) -> [String: Any] {
        var body: [String: Any] = [
            "model": config.model,
            "system": request.system,
            "messages": messages(request, carryReasoning: carryReasoning),
            "temperature": config.temperature,
            "max_tokens": config.maxTokens,
            "stream": true,
            "thinking": ["type": "enabled"],
        ]
        if !request.tools.isEmpty { body["tools"] = request.tools.map(tool) }
        if let effort = config.reasoningEffortSource.map({ $0() }) ?? config.reasoningEffort { body["output_config"] = ["effort": effort] }
        return body
    }

    static func tool(_ spec: ToolSpec) -> [String: Any] {
        var tool: [String: Any] = ["name": spec.name, "description": spec.description, "input_schema": OpenAICompatibleClient.parameterSchema(spec)]
        if spec.deferred { tool["defer_loading"] = true }
        return tool
    }

    static func messages(_ request: ModelRequest, carryReasoning: Bool) -> [[String: Any]] {
        let loadable = Set(request.tools.filter(\.deferred).map(\.name))
        var messages: [[String: Any]] = []
        /// 同一条回复的几个结果放在一条 user 消息里,紧跟着那条回复
        var results: [[String: Any]] = []
        func flush() {
            guard !results.isEmpty else { return }
            messages.append(["role": "user", "content": results])
            results = []
        }
        for item in request.items {
            if case .toolResult(let callID, let name, let result) = item {
                results.append(["type": "tool_result", "tool_use_id": callID, "content": content(of: result, tool: name, loadable: loadable)])
                continue
            }
            flush()
            switch item {
            case .user(let text): messages.append(user(text, jpegs: []))
            case .userWithImages(let text, let images): messages.append(user(text, jpegs: images.compactMap(\.jpeg)))
            case .observation(let observation): messages.append(user(observation.text, jpegs: [observation.imageJPEG].compactMap(\.self)))
            // 内容为空的消息接口不收
            case .assistant(let reply) where reply.text.isEmpty && reply.calls.isEmpty: break
            case .assistant(let reply): messages.append(["role": "assistant", "content": blocks(of: reply, carryReasoning: carryReasoning)])
            case .toolResult: break
            }
        }
        flush()
        // 状态块沉到请求尾部,同 chat/completions 那边
        if let context = request.runtimeContext { messages.append(["role": "system", "content": context]) }
        return messages
    }

    /// 加载工具的结果放工具引用:定义由接口接在这个位置。引用的工具这次清单里没有(MCP 断开了)接口会拒收整个请求,那些不引用
    private static func content(of result: ToolResult, tool name: String, loadable: Set<String>) -> Any {
        let loaded = name == ToolLoading.toolName ? ToolLoading.names(in: result).filter(loadable.contains) : []
        let text = OpenAICompatibleClient.resultText(name: name, result)
        guard !loaded.isEmpty else { return text }
        let references = loaded.map { ["type": "tool_reference", "tool_name": $0] }
        // 只加载了一部分的,剩下那几行(没有找到、还没加载)也要让模型看到
        return result.detail.contains("\n") ? references + [["type": "text", "text": text]] : references
    }

    private static func user(_ text: String, jpegs: [Data]) -> [String: Any] {
        guard !jpegs.isEmpty else { return ["role": "user", "content": text] }
        let images: [[String: Any]] = jpegs.map {
            ["type": "image", "source": ["type": "base64", "media_type": "image/jpeg", "data": $0.base64EncodedString()]]
        }
        return ["role": "user", "content": images + (text.isEmpty ? [] : [["type": "text", "text": text]])]
    }

    private static func blocks(of reply: AssistantMessage, carryReasoning: Bool) -> [[String: Any]] {
        var blocks: [[String: Any]] = []
        if carryReasoning, let reasoning = reply.reasoning, !reasoning.isEmpty { blocks.append(["type": "thinking", "thinking": reasoning]) }
        if !reply.text.isEmpty { blocks.append(["type": "text", "text": reply.text]) }
        return blocks + reply.calls.map { call in
            let input = try? JSONSerialization.jsonObject(with: Data(call.arguments.encoded().utf8))
            return ["type": "tool_use", "id": call.id, "name": call.name, "input": input as? [String: Any] ?? [:]]
        }
    }
}

/// Anthropic Messages 的流:内容块按 index 攒,参数 JSON 分片接起来
struct MessagesAccumulator: ReplyAccumulating {
    private struct Block { var id = "", name = "", arguments = "" }

    private(set) var finishReason: String?
    private(set) var endpointError: String?
    private var text = ""
    private var reasoning = ""
    private var calls: [Int: Block] = [:]
    /// 开头报一次、结尾再报一次,后到的为准
    private var counts: [String: Int] = [:]

    /// 接口的输入不含命中缓存的那部分,加回来才与 chat/completions 同口径
    var usage: TokenUsage? {
        guard let fresh = counts["input_tokens"], let output = counts["output_tokens"] else { return nil }
        let cached = counts["cache_read_input_tokens"]
        return TokenUsage(input: fresh + (cached ?? 0) + (counts["cache_creation_input_tokens"] ?? 0), output: output, cachedInput: cached)
    }

    mutating func consume(_ payload: String) -> String {
        guard let event = try? JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any] else { return "" }
        if let error = event["error"] as? [String: Any] {
            endpointError = (error["message"] as? String) ?? "\(error)"
            return ""
        }
        let index = event["index"] as? Int ?? 0
        switch event["type"] as? String {
        case "message_start":
            count((event["message"] as? [String: Any])?["usage"])
        case "content_block_start":
            guard let block = event["content_block"] as? [String: Any] else { return "" }
            if block["type"] as? String == "tool_use" {
                calls[index] = Block(id: block["id"] as? String ?? "", name: block["name"] as? String ?? "")
            }
            return take(block)
        case "content_block_delta":
            guard let delta = event["delta"] as? [String: Any] else { return "" }
            calls[index]?.arguments += delta["partial_json"] as? String ?? ""
            return take(delta)
        case "message_delta":
            count(event["usage"])
            if let reason = (event["delta"] as? [String: Any])?["stop_reason"] as? String { finishReason = Self.finish(reason) }
        default: break
        }
        return ""
    }

    private mutating func take(_ part: [String: Any]) -> String {
        reasoning += part["thinking"] as? String ?? ""
        let words = part["text"] as? String ?? ""
        text += words
        return words
    }

    private mutating func count(_ raw: Any?) {
        for (key, value) in raw as? [String: Any] ?? [:] { if let number = value as? Int { counts[key] = number } }
    }

    private static func finish(_ reason: String) -> String {
        switch reason {
        case "end_turn", "stop_sequence": "stop"
        case "max_tokens": "length"
        case "tool_use": "tool_calls"
        case "refusal": "sensitive"
        default: reason
        }
    }

    func message() -> AssistantMessage? {
        StreamAccumulator.assemble(text: text, reasoning: reasoning,
                                   calls: calls.sorted { $0.key < $1.key }.map { ($0.value.id, $0.value.name, $0.value.arguments) })
    }
}
