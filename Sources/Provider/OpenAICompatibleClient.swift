import AgentCore
import Foundation

/// OpenAI 兼容 chat/completions 流式客户端(ADR-0004;GLM 等端点通用)。
///
/// 只做「中立会话 ↔ 线上协议」翻译,不含任何提示词/业务策略:
/// - `.user` / `.observation` → role:user(观察带图时为 content 数组)
/// - `.assistant` → role:assistant + tool_calls(arguments 由 JSONEncoder 编码,转义正确);带思考的回复把 `reasoning_content` 原样带回
/// - `.toolResult` → role:tool(带 tool_call_id)
/// 流式:SSE `data:` 行 → 文本增量即时上报;tool_calls 分片按 index 拼接,结束时一次给出。
/// 模型名恒为 `model`;带图请求发给哪个模型由外层的 `ImageRoutingModel` 定。
/// 智谱专有的参数(`tool_stream`、`thinking`、`reasoning_effort`)只发给智谱的主机(按 `baseURL` 判),别家会拒未知字段。
/// 给了 `config.messagesURL` 时,带着加载工具的请求改说 Anthropic Messages 格式(`MessagesWire`),往返、重试、报错同一套。
public struct OpenAICompatibleClient: LanguageModel {
    /// 一次流式 HTTP 往返:返回响应行流 + 响应头(注入点:真实现 URLSession.bytes,单测喂固定行)。
    public typealias Transporting = @Sendable (_ request: URLRequest) async throws
        -> (lines: AsyncThrowingStream<String, Error>, response: HTTPURLResponse)

    public struct Config: Sendable {
        public let apiKey: String
        /// Anthropic Messages 格式的接口地址(nil = 没有)。只有对话中途要加载工具的请求走它:别的请求在 chat/completions 上
        /// 连新会话的第一次都能命中缓存,它做不到(ADR-0026 第 23 节)
        public var messagesURL: URL?
        public var model: String = "glm-5.3"
        public var baseURL: URL
        public var timeout: TimeInterval = 60
        public var temperature: Double = 0.2
        public var maxTokens: Int = 2048
        /// GLM 特有:不开则流式下工具调用整段缓冲后一次下发;非 GLM 端点一律不发
        public var toolStream: Bool = true
        /// 思考强度 "low" | "high" | "max"(nil = 不传,用端点默认)。
        /// glm-5.x 始终思考、不能关(实测 HTTP 400 code 1210),只能调强度;语音 Agent 单步 GUI 决策用 low
        public var reasoningEffort: String?
        /// 思考强度的来源:给了就每次请求现问它(盖过 `reasoningEffort`;返回 nil = 不传)。
        /// 用户在设置或对话窗口里切档,下一次请求就用新档,不用重启
        public var reasoningEffortSource: (@Sendable () -> String?)?
        /// 保留式思考(ADR-0026 第 5 节):开了请求里带 `thinking.clear_thinking: false`。这个字段本身默认不开;
        /// 回传开着时它会跟着开(组请求时一起判断),不用另设——按智谱文档,不开它服务端按默认把早先的思考清掉,回传就白花输入 token。
        /// 线上形状 2026-12-18 实测过(ADR-0026 第 19 节):传了不报错,不改输入 token
        public var clearThinking: Bool = false
        /// 思考回传(ADR-0026 第 5 节):开了就把流里的 `reasoning_content` 原样存进回复,下次请求在这条回复上原样带回。
        /// 这个字段的默认值是关,应用装配时按设置填(Vela 的设置里默认开,2026-12-18 用户定)。线上形状 2026-12-18 实测过:
        /// 回传被接受、计入输入 token;被打断的半句、跨用户的一轮这些历史形状接口也都收下(ADR-0026 第 5 节)。
        /// 开关管两头:账上留着思考的记录(开着时记下的),到了关着开关的客户端这里也不发
        public var carryReasoning: Bool = false
        /// 思考回传的来源:给了就每次请求现问它(盖过 `carryReasoning`);设置里切了,下一次请求就用新值,不用重启
        public var carryReasoningSource: (@Sendable () -> Bool)?

        /// 这次请求回不回传思考
        var carriesReasoning: Bool { carryReasoningSource.map { $0() } ?? carryReasoning }

        public init(apiKey: String, baseURL: URL = ModelEndpoint.default.requestURL) {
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
                    let urlRequest = try buildRequest(request)
                    let accumulator: any ReplyAccumulating = messagesURL(for: request) == nil ? StreamAccumulator() : MessagesAccumulator()
                    // 首个增量之前的瞬时失败(网络/5xx/429)重试一次;已吐出增量后不重试(面板文字会重复);
                    // 取消、超时、4xx 绝不重试
                    var yielded = false
                    let reply: ModelReply
                    do {
                        reply = try await attempt(urlRequest, accumulator) { yielded = true; continuation.yield(.textDelta($0)) }
                    } catch let error as ModelError where !yielded && error.isRetryable && !Task.isCancelled {
                        reply = try await attempt(urlRequest, accumulator) { continuation.yield(.textDelta($0)) }
                    }
                    // 用量与结束原因在结束事件之前发(ADR-0026 第 3 节、4.2):抛错的那次尝试不发,重试成功了只发成功那次的
                    // 先结束原因、后用量:与数据块里的先后一样(用量在最后一块)
                    if let finish = reply.finish { continuation.yield(.finished(finish)) }
                    if let usage = reply.usage { continuation.yield(.usage(usage)) }
                    continuation.yield(.done(reply.message))
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    // MARK: - 往返

    /// 一次成功的往返:回复、接口回报的用量与结束原因(没回报的为 nil)
    struct ModelReply {
        let message: AssistantMessage
        let usage: TokenUsage?
        let finish: ModelFinishReason?
    }

    /// 这次请求走不走 Anthropic Messages 格式;不走为 nil
    private func messagesURL(for request: ModelRequest) -> URL? {
        request.tools.contains { $0.name == ToolLoading.toolName } ? config.messagesURL : nil
    }

    private func attempt(_ request: URLRequest, _ empty: any ReplyAccumulating, onText: (String) -> Void) async throws -> ModelReply {
        let lines: AsyncThrowingStream<String, Error>
        let response: HTTPURLResponse
        do {
            (lines, response) = try await transport(request)
        } catch {
            throw Self.translate(error)
        }
        guard (200..<300).contains(response.statusCode) else {
            var body = ""
            for try await line in lines.prefix(50) { body += line }
            // 上下文超长单独报:循环据此强制压缩后重发(ADR-0024 4.8 第 3 条)
            if ContextOverflowMatcher.matches(status: response.statusCode, body: body) {
                throw ContextWindowExceeded(detail: scrubbed(body))
            }
            throw ModelError.http(response.statusCode, scrubbed(body), retryAfter: Self.retryAfter(response))
        }

        var accumulator = empty
        var sawDone = false
        var emittedText = false
        do {
            for try await line in lines {
                guard let payload = Self.payload(of: line) else { continue }
                if payload == "[DONE]" { sawDone = true; break }
                let delta = accumulator.consume(payload)
                if !delta.isEmpty { emittedText = true; onText(delta) }
            }
        } catch {
            throw Self.translate(error)
        }
        if let endpointError = accumulator.endpointError {
            // 只在还没推出任何文字增量时才认作超长:已经推出去的话,循环强制压缩后重发会让流式文字在面板上重复一遍
            if !emittedText, ContextOverflowMatcher.matches(body: endpointError) { throw ContextWindowExceeded(detail: scrubbed(endpointError)) }
            throw ModelError.badResponse("端点报错:\(scrubbed(endpointError))")
        }
        // 结束原因异常的回复:被安全策略拦截的一律不用,这类回复里的调用绝不能拿去执行。
        // 输出被截断的照常交付,带上结束原因 `.length`(ADR-0026 4.2)——调用留不留由循环定(全部不留),已写完的文字是产出
        switch accumulator.finishReason {
        case "length": break
        case "sensitive": throw ModelError.badResponse("内容被模型安全策略拦截")
        case "network_error": throw ModelError.transportFailed("模型推理中断")
        // 流式数据块的结束原因里有「超出上下文窗口」这一种(智谱文档:表示超出模型上下文窗口):照 HTTP 报超长那条路走,循环强制压缩后重发
        // (ADR-0024 4.8 第 3 条)。已经推出过文字的不认作超长,理由同上——重发会让流式文字重复一遍
        case "model_context_window_exceeded" where !emittedText:
            throw ContextWindowExceeded(detail: "结束原因 model_context_window_exceeded(超出模型上下文窗口)")
        case nil where !sawDone: throw ModelError.transportFailed("响应流意外结束")
        default: break
        }
        guard let collected = accumulator.message() else {
            throw ModelError.emptyReply
        }
        // 没开回传就不留思考:与从前逐字相同
        let message = config.carriesReasoning ? collected : AssistantMessage(text: collected.text, calls: collected.calls)
        return ModelReply(message: message, usage: accumulator.usage,
                          finish: accumulator.finishReason.map(ModelFinishReason.init(wire:)))
    }

    /// 服务器回的文字进错误之前先把自己的 key 换掉:错误会上面板,也会作为工具结果进模型。
    /// 不到 8 个字符的不换:那是给不校验 key 的本机服务随便填的,换了反而把错误码这些打碎
    private func scrubbed(_ text: String) -> String {
        guard config.apiKey.count >= Self.shortestSecretKey else { return text }
        // JSON 里斜杠可能转义成 \/
        return [config.apiKey, config.apiKey.replacingOccurrences(of: "/", with: "\\/")]
            .reduce(text) { $0.replacingOccurrences(of: $1, with: "〔API key〕") }
    }

    static let shortestSecretKey = 8

    /// 服务器要求等多久再试(`Retry-After` 响应头:秒数,或一个时间点):没给、认不得为 nil。
    /// 秒数最多按一天算:再大没有意义,原样换算成时长会溢出崩溃
    static func retryAfter(_ response: HTTPURLResponse, now: Date = Date()) -> Duration? {
        guard let raw = response.value(forHTTPHeaderField: "Retry-After")?.trimmingCharacters(in: .whitespaces) else { return nil }
        if let seconds = Double(raw), seconds >= 0 { return .seconds(min(seconds, Self.retryAfterCeiling)) }
        guard let date = DateFormatter.retryAfter.date(from: raw), date > now else { return nil }
        return .seconds(min(date.timeIntervalSince(now), Self.retryAfterCeiling))
    }

    /// `Retry-After` 按秒算的上限(一天)
    static let retryAfterCeiling: Double = 86_400

    /// 取消如实报取消(URLSession 取消表现为 URLError.cancelled),其余归传输失败。
    private static func translate(_ error: Error) -> Error {
        if error is CancellationError || error is ModelError || error is ContextWindowExceeded { return error }
        if let urlError = error as? URLError {
            if urlError.code == .cancelled { return CancellationError() }
            if urlError.code == .timedOut { return ModelError.timedOut }
        }
        return ModelError.transportFailed(error.localizedDescription)
    }

    /// SSE `data:` 行 → 负载(跳过 event:/注释/空行)。
    static func payload(of line: String) -> String? {
        guard line.hasPrefix("data:") else { return nil }
        let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
        return payload.isEmpty ? nil : payload
    }

    // MARK: - 请求构造(内部可见,单测直测)

    func buildRequest(_ request: ModelRequest) throws -> URLRequest {
        let messagesURL = messagesURL(for: request)
        var urlRequest = URLRequest(url: messagesURL ?? config.baseURL)
        urlRequest.httpMethod = "POST"
        urlRequest.timeoutInterval = config.timeout
        // 本机服务可以没有 key:不发空的 Authorization
        if !config.apiKey.isEmpty { urlRequest.setValue("Bearer \(config.apiKey)", forHTTPHeaderField: "Authorization") }
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")

        // 一个请求里回传开关只读一次:发出去的思考与 thinking 参数要么配对、要么都不带,不因为设置恰好在这中间被改而不配对
        let carries = config.carriesReasoning
        if messagesURL != nil {
            urlRequest.setValue(MessagesWire.version, forHTTPHeaderField: "anthropic-version")
            if let session = request.sessionID { urlRequest.setValue(session, forHTTPHeaderField: MessagesWire.sessionHeader) }
            if request.tools.contains(where: \.deferred) { urlRequest.setValue(MessagesWire.deferredToolsBeta, forHTTPHeaderField: "anthropic-beta") }
            urlRequest.httpBody = try JSONSerialization.data(
                withJSONObject: MessagesWire.body(request, config: config, carryReasoning: carries), options: [.sortedKeys])
            return urlRequest
        }
        var body: [String: Any] = [
            "model": config.model,
            "messages": Self.messages(system: request.system, items: request.items, runtimeContext: request.runtimeContext,
                                      carryReasoning: carries),
            "temperature": config.temperature,
            "max_tokens": config.maxTokens,
            "stream": true,
        ]
        let isGLM = ModelEndpoint.isGLM(host: config.baseURL.host)
        if !request.tools.isEmpty {
            body["tools"] = Self.toolsArray(request.tools)
            if isGLM && config.toolStream { body["tool_stream"] = true }
        }
        if isGLM {
            let effort = config.reasoningEffortSource.map { $0() } ?? config.reasoningEffort
            if let effort { body["reasoning_effort"] = effort }
            if config.clearThinking || carries { body["thinking"] = ["clear_thinking": false] }
        }
        // 键序固定:字典的遍历顺序每次都可能不同,不固定的话同一份工具声明次次写法不一样,前缀缓存(只认逐字相同的开头)很难命中
        urlRequest.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        return urlRequest
    }

    /// `carryReasoning`:开了才把回复里的思考带回(ADR-0026 第 5 节)。开关管两头——账上留着思考的记录,到了关着开关的客户端这里也不发
    static func messages(system: String, items: [ConversationItem], runtimeContext: String? = nil,
                         carryReasoning: Bool = false) -> [[String: Any]] {
        var messages: [[String: Any]] = [["role": "system", "content": system]]
        for item in items {
            switch item {
            case .user(let text):
                messages.append(["role": "user", "content": text])
            case .userWithImages(let text, let images):
                messages.append(userMessage(text: text, jpegs: images.compactMap(\.jpeg)))
            case .observation(let observation):
                messages.append(userMessage(text: observation.text, jpegs: [observation.imageJPEG].compactMap { $0 }))
            case .assistant(let reply):
                messages.append(assistantMessage(reply, carryingReasoning: carryReasoning))
            case .toolResult(let callID, let name, let result):
                messages.append(["role": "tool", "tool_call_id": callID, "content": resultText(name: name, result)])
            }
        }
        // 状态块沉到请求尾部(前缀缓存友好):易变内容绝不进 system
        if let runtimeContext {
            messages.append(["role": "system", "content": runtimeContext])
        }
        return messages
    }

    /// 工具结果说给模型听的样子。票 A-2:效果分档带上(重试语义);nil(只读工具/参数校验)不加标签
    static func resultText(name: String, _ result: ToolResult) -> String {
        let tag = result.effect?.modelTag.map { "\n\($0)" } ?? ""
        return "工具 \(name) 执行\(result.ok ? "成功" : "失败"):\(result.detail)\(tag)"
    }

    /// user 消息:有图 → content 数组(image_url 依次在前、text 在后);无图 → 纯文本。
    static func userMessage(text: String, jpegs: [Data]) -> [String: Any] {
        guard !jpegs.isEmpty else { return ["role": "user", "content": text] }
        let images: [[String: Any]] = jpegs.map {
            ["type": "image_url", "image_url": ["url": "data:image/jpeg;base64," + $0.base64EncodedString()]]
        }
        return ["role": "user", "content": images + [["type": "text", "text": text]]]
    }

    static func assistantMessage(_ reply: AssistantMessage, carryingReasoning: Bool) -> [String: Any] {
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
        // 思考原样带回(ADR-0026 第 5 节):智谱文档要求与模型当时生成的序列逐字一致、不重排;没有就不带这个键
        if carryingReasoning, let reasoning = reply.reasoning, !reasoning.isEmpty { message["reasoning_content"] = reasoning }
        return message
    }

    /// [ToolSpec] → OpenAI 风格 tools 数组。
    static func toolsArray(_ specs: [ToolSpec]) -> [[String: Any]] {
        specs.map { spec in
            ["type": "function",
             "function": ["name": spec.name, "description": spec.description, "parameters": parameterSchema(spec)] as [String: Any]]
        }
    }

    /// 参数表写成 JSON Schema
    static func parameterSchema(_ spec: ToolSpec) -> [String: Any] {
        var properties: [String: Any] = [:]
        for p in spec.parameters {
            properties[p.name] = ["type": p.type, "description": p.description]
        }
        return ["type": "object", "properties": properties, "required": spec.parameters.filter(\.required).map(\.name)]
    }

    /// URLSession 真传输(逐行)。重定向一律不跟:307 / 308 会把整段对话原样发给对方指定的主机,3xx 按 HTTP 错误报
    @Sendable public static func urlSessionTransport(_ request: URLRequest) async throws
        -> (lines: AsyncThrowingStream<String, Error>, response: HTTPURLResponse) {
        let session = request.url.map(session(for:)) ?? .shared
        let (bytes, response) = try await session.bytes(for: request, delegate: RedirectRefuser())
        guard let http = response as? HTTPURLResponse else {
            throw ModelError.transportFailed("非 HTTP 响应")
        }
        let lines = AsyncThrowingStream<String, Error> { continuation in
            let task = Task {
                do {
                    for try await line in bytes.lines { continuation.yield(line) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
        return (lines, http)
    }
}

extension OpenAICompatibleClient {
    /// 本机回环的请求不经系统代理(代理到不了本机的服务,还会看到请求内容),别的主机走共享会话
    static func session(for url: URL) -> URLSession {
        ModelEndpoint.isLoopback(host: url.host) ? loopbackSession : .shared
    }

    private static let loopbackSession: URLSession = {
        let configuration = URLSessionConfiguration.default
        configuration.connectionProxyDictionary = [:]
        return URLSession(configuration: configuration)
    }()
}

/// 任务级代理:任何重定向都不跟
final class RedirectRefuser: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

/// SSE chunk 累加器(纯逻辑):文本增量直通,tool_calls 分片按 index 拼接。
struct StreamAccumulator: ReplyAccumulating {
    private(set) var text = ""
    private(set) var finishReason: String?
    /// 接口回报的用量(ADR-0026 第 3 节):流式在最后一个数据块,没回报为 nil。只认数字,编不出来
    private(set) var usage: TokenUsage?
    /// 流里带来的思考(`reasoning_content`,分片按先后接起来;ADR-0026 第 5 节)。开不开回传都攒着,留不留由客户端定
    private(set) var reasoning = ""
    /// 200 响应里夹带的错误(GLM 会这样返回部分业务错误)
    private(set) var endpointError: String?
    private var calls: [Int: (id: String, name: String, arguments: String)] = [:]
    private var lastIndex = 0

    /// 消费一个 data 负载,返回本片文本增量(无则空串;思考文本 reasoning_content 不外发,只攒在 `reasoning` 里)。
    mutating func consume(_ payload: String) -> String {
        guard let obj = try? JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any] else { return "" }
        if let reported = Self.usage(of: obj["usage"]) { usage = reported }
        if let error = obj["error"] as? [String: Any] {
            endpointError = (error["message"] as? String) ?? "\(error)"
            return ""
        }
        guard let choice = (obj["choices"] as? [[String: Any]])?.first else { return "" }
        if let reason = choice["finish_reason"] as? String { finishReason = reason }
        guard let delta = choice["delta"] as? [String: Any] else { return "" }

        for raw in delta["tool_calls"] as? [[String: Any]] ?? [] {
            let id = raw["id"] as? String ?? ""
            // 正常按 index 拼;缺 index 时:带了新 id = 新调用,否则续在上一个调用后面
            var index = raw["index"] as? Int ?? lastIndex
            if raw["index"] == nil, !id.isEmpty, let existing = calls[index], !existing.id.isEmpty, existing.id != id {
                index = (calls.keys.max() ?? -1) + 1
            }
            lastIndex = index
            let function = raw["function"] as? [String: Any] ?? [:]
            var entry = calls[index] ?? (id: "", name: "", arguments: "")
            if !id.isEmpty { entry.id = id }
            if let name = function["name"] as? String, !name.isEmpty { entry.name = name }
            entry.arguments += function["arguments"] as? String ?? ""
            calls[index] = entry
        }
        let content = delta["content"] as? String ?? ""
        text += content
        if let thought = delta["reasoning_content"] as? String { reasoning += thought }
        return content
    }

    /// 数据块里的 `usage` 整理成中立形态。形状按接口文档写:输入、输出、合计在顶上;命中缓存的输入、是思考的输出在明细对象里,
    /// 旧写法放在顶上;两种都认。真实响应的字段形状还没拿真请求验过(ADR-0026 第 3 节):对不上时改这里,不改中立类型
    /// 输入、输出两项不齐就当没回报(合计只是它们的和)
    static func usage(of raw: Any?) -> TokenUsage? {
        guard let object = raw as? [String: Any] else { return nil }
        func number(_ keys: [String], in parent: [String: Any] = object) -> Int? {
            for key in keys {
                // 布尔在 JSON 里也桥接成 NSNumber,先排掉
                if let number = parent[key] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() { return number.intValue }
                if let text = parent[key] as? String, let value = Int(text) { return value }
            }
            return nil
        }
        guard let input = number(["prompt_tokens", "input_tokens"]),
              let output = number(["completion_tokens", "output_tokens"]) else { return nil }
        let details: (String) -> [String: Any] = { object[$0] as? [String: Any] ?? [:] }
        return TokenUsage(input: input, output: output,
                          cachedInput: number(["cached_tokens"], in: details("prompt_tokens_details")) ?? number(["cached_tokens"]),
                          reasoningOutput: number(["reasoning_tokens"], in: details("completion_tokens_details")) ?? number(["reasoning_tokens"]),
                          total: number(["total_tokens"]))
    }

    /// 汇总;既无文本也无调用 → nil。
    func message() -> AssistantMessage? {
        Self.assemble(text: text, reasoning: reasoning, calls: calls.sorted { $0.key < $1.key }.map(\.value))
    }

    static func assemble(text: String, reasoning: String, calls: [(id: String, name: String, arguments: String)]) -> AssistantMessage? {
        let assembled = calls.compactMap { entry -> ToolCall? in
            guard !entry.name.isEmpty else { return nil }
            let arguments = JSONValue.parse(entry.arguments) ?? .object([:])
            // 接口没给 id:兜底带一段随机串,连续两步调同一个工具也不撞(任务卡按调用 id 对步)
            let id = entry.id.isEmpty ? "call_\(entry.name)_\(UUID().uuidString.prefix(8).lowercased())" : entry.id
            return ToolCall(id: id, name: entry.name, arguments: arguments)
        }
        guard !text.isEmpty || !assembled.isEmpty else { return nil }
        return AssistantMessage(text: text, calls: assembled, reasoning: reasoning.isEmpty ? nil : reasoning)
    }
}

/// `Retry-After` 头里的 HTTP 时间写法(RFC 9110 的 IMF-fixdate)。格式固定,建一次留着用
extension DateFormatter {
    static let retryAfter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter
    }()
}
