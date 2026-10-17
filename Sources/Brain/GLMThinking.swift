import Foundation

/// GLM 直连大脑(ADR-0004 LLM 原生回路;spike 版工具目录由 Tools 模块提供)。
///
/// 模型策略(docs/roadmap.md):带截图 → 视觉模型(glm-5.3-flash);
/// 无截图/视觉失败一次 → 降级纯文本(glm-5.3)。
/// GLM 是思考模型:正文在 `content`,`reasoning_content` 单独字段——**只取 content**,
/// 再经 JSON 抽取(容错 ```json 围栏与前后闲话)落到 `AgentDecision`。
///
/// 传输层 `Transporting` 可注入:真实现 URLSession,单测喂固定响应。
public struct GLMThinking: Thinking {
    /// 一次 HTTP 往返的抽象(注入点)。
    public typealias Transporting = @Sendable (_ request: URLRequest) async throws -> (Data, HTTPURLResponse)

    public struct Config: Sendable {
        public let apiKey: String
        /// 纯文本模型(无截图时)
        public var textModel: String = "glm-5.3"
        /// 视觉模型(带截图时)
        public var visionModel: String = "glm-5.3-flash"
        public var baseURL: URL
        public var timeout: TimeInterval = 60

        public init(apiKey: String, baseURL: URL = URL(string: "https://open.bigmodel.cn/api/paas/v4/chat/completions")!) {
            self.apiKey = apiKey
            self.baseURL = baseURL
        }
    }

    private let config: Config
    private let transport: Transporting
    /// 工具目录文案(系统提示词的一部分,来自 Tools 模块的单一事实源;spike 注入)
    private let toolCatalog: String

    public init(config: Config, toolCatalog: String, transport: @escaping Transporting = Self.urlSessionTransport) {
        self.config = config
        self.toolCatalog = toolCatalog
        self.transport = transport
    }

    public func decide(transcript: String, turns: [AgentTurn] = [], context: ContextPack) async throws -> AgentDecision {
        let request = try buildRequest(transcript: transcript, turns: turns, context: context, model: model(for: context))
        // 传输失败/5xx 重试一次(评审 I6:网络抖动不该夭折多步任务)
        let data: Data
        do {
            let (first, _) = try await call(request)
            data = first
        } catch {
            let (second, _) = try await call(request)
            data = second
        }
        let decision = try Self.parse(data)
        // 视觉链路解析失败 → 纯文本重试一次(截图损坏/模型拒答等)
        if decision == nil, context.screenshotJPEG != nil {
            let fallback = try buildRequest(transcript: transcript, turns: turns, context: noScreenshot(context), model: config.textModel)
            let (data2, _) = try await call(fallback)
            if let second = try Self.parse(data2) { return second }
        }
        // 评审 F3:解析失败必须显式报错——绝不把闲话伪装成"收口成功"
        guard let decision else {
            let tail = Self.contentText(of: data).map { "(正文尾 60 字:\(String($0.suffix(60))))" } ?? "(无正文)"
            throw ThinkingError.badResponse("决策 JSON 解析失败 \(tail)")
        }
        return decision
    }

    // MARK: - 请求构造

    private func model(for context: ContextPack) -> String {
        context.screenshotJPEG == nil ? config.textModel : config.visionModel
    }

    private func noScreenshot(_ context: ContextPack) -> ContextPack {
        ContextPack(
            frontmostApp: context.frontmostApp,
            frontmostBundleID: context.frontmostBundleID,
            windowTitle: context.windowTitle,
            screenshotJPEG: nil,
            capturedAt: context.capturedAt
        )
    }

    func buildRequest(transcript: String, turns: [AgentTurn] = [], context: ContextPack, model: String) throws -> URLRequest {
        var request = URLRequest(url: config.baseURL)
        request.httpMethod = "POST"
        request.timeoutInterval = config.timeout
        request.setValue("Bearer \(config.apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        let meta = """
        前台应用:\(context.frontmostApp);窗口标题:\(context.windowTitle.isEmpty ? "(无)" : context.windowTitle);\
        时间戳:\(Int(context.capturedAt))
        """
        let system = """
        你是 macOS 语音助手 Vela 的大脑。用户对着麦克风说了一句话,你结合当前屏幕上下文做决策。
        可用工具目录:
        \(toolCatalog)
        输出契约:只输出一个 JSON 对象,不要任何其他文字或代码围栏,形如:
        {"say":"给用户的一句播报","tool":"open_app","args":{"name":"微信"}}
        不需要动作用任何工具时,"tool" 设为 null。永远给用户一句简短 say(中文)。
        多步任务:一次只决定**下一个**动作;工具结果会回喂给你,结合新屏幕继续决定;
        全部做完后输出 tool=null 的收口播报。最多几步,能一步完成就不要拆。
        """
        // 首条用户消息(带图/上下文);后续轮次 = assistant 决策 JSON + 工具结果回喂
        var messages: [[String: Any]] = [["role": "system", "content": system]]
        var firstUser: [String: Any]
        if let jpeg = context.screenshotJPEG {
            let dataURL = "data:image/jpeg;base64," + jpeg.base64EncodedString()
            firstUser = [
                "role": "user",
                "content": [
                    ["type": "image_url", "image_url": ["url": dataURL]],
                    ["type": "text", "text": "当前屏幕截图与上下文(实时采集)。\n\(meta)\n\n用户说:「\(transcript)」"],
                ],
            ]
        } else {
            firstUser = [
                "role": "user",
                "content": "上下文(实时采集,无截图权限):\(meta)\n\n用户说:「\(transcript)」",
            ]
        }
        messages.append(firstUser)

        // 历史轮次:assistant 的决策(原 JSON 形状回放)与工具结果交替
        for turn in turns {
            switch turn {
            case .decision(let d):
                let json = Self.encodeDecision(d)
                messages.append(["role": "assistant", "content": json])
            case .toolResult(let tool, let ok, let detail):
                let outcome = ok ? "成功" : "失败"
                messages.append([
                    "role": "user",
                    "content": "工具 \(tool) 执行\(outcome):\(detail)\n(屏幕已变化,以下是新上下文:\(meta)。继续决定下一个动作,或 tool=null 收口。)",
                ])
            }
        }

        let body: [String: Any] = [
            "model": model,
            "messages": messages,
            "temperature": 0.2,
            "max_tokens": 2048,
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    private func call(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response): (Data, HTTPURLResponse)
        do {
            (data, response) = try await transport(request)
        } catch {
            throw ThinkingError.transportFailed(error.localizedDescription)
        }
        guard (200..<300).contains(response.statusCode) else {
            throw ThinkingError.http(response.statusCode, String(data: data, encoding: .utf8) ?? "")
        }
        return (data, response)
    }

    // MARK: - 响应解析(静态:单测直测)

    /// 从完整响应体抽 `AgentDecision`;正文抽不出合法 JSON 返回 nil(调用方降级)。
    static func parse(_ data: Data) throws -> AgentDecision? {
        guard let text = contentText(of: data) else { return nil }
        guard let payload = extractJSONObject(from: text),
              let obj = try? JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any]
        else { return nil }
        let say = (obj["say"] as? String) ?? ""
        // 评审 S2:模型偶发输出 "tool":"" —— 空串/空白一律归为 nil(不当真工具执行)
        let rawTool = (obj["tool"] as? String)?.trimmingCharacters(in: .whitespaces)
        let tool = (rawTool?.isEmpty ?? true) ? nil : rawTool
        let args = (obj["args"] as? [String: Any])?.compactMapValues { "\($0)" } ?? [:]
        if say.isEmpty && tool == nil { return nil }
        return AgentDecision(say: say.isEmpty ? "好的" : say, tool: tool, args: args)
    }

    /// 取 `choices[0].message.content`(GLM 思考模型的正文;reasoning_content 不取)。
    static func contentText(of data: Data) -> String? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = obj["choices"] as? [[String: Any]],
              let message = choices.first?["message"] as? [String: Any],
              let content = message["content"] as? String
        else { return nil }
        return content
    }

    /// 从可能带围栏/前后闲话的文本里抠出第一个平衡的 {...} JSON 对象。
    static func extractJSONObject(from text: String) -> String? {
        guard let start = text.firstIndex(of: "{") else { return nil }
        var depth = 0
        var inString = false
        var previous: Character = " "
        var index = start
        while index < text.endIndex {
            let ch = text[index]
            if inString {
                if ch == "\\" {
                    // 跳过转义字符:直接前进到下一个字符(循环自增后再越过一个)
                    index = text.index(after: index)
                    if index >= text.endIndex { break }
                } else if ch == "\"" && previous != "\\" {
                    inString = false
                }
            } else {
                if ch == "\"" { inString = true }
                else if ch == "{" { depth += 1 }
                else if ch == "}" {
                    depth -= 1
                    if depth == 0 {
                        return String(text[start...index])
                    }
                }
            }
            previous = ch
            index = text.index(after: index)
        }
        return nil
    }

    // MARK: - API key 解析

    /// 依序:进程环境变量 → `~/.zshrc` 里 `export ZAI_API_KEY="..."`(Finder 启动无环境时兜底)。
    /// `zshrcPath` 参数化:单测注入临时文件,绝不把真 key 带进测试输出。
    public static func resolveAPIKey(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        zshrcPath: String = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".zshrc").path
    ) -> String? {
        if let key = environment["ZAI_API_KEY"], !key.isEmpty { return key }
        guard let content = try? String(contentsOfFile: zshrcPath, encoding: .utf8) else { return nil }
        for line in content.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("export"), trimmed.contains("ZAI_API_KEY") else { continue }
            // export ZAI_API_KEY="sk-xxx" / export ZAI_API_KEY=sk-xxx
            let parts = trimmed.split(separator: "=", maxSplits: 1)
            guard parts.count == 2 else { continue }
            var value = parts[1].trimmingCharacters(in: .whitespaces)
            value = value.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
            if !value.isEmpty { return value }
        }
        return nil
    }

    /// 决策 → 回放 JSON(多轮 assistant 消息;尽力还原,参数序稳定)。
    static func encodeDecision(_ d: AgentDecision) -> String {
        let args = d.args
            .sorted { $0.key < $1.key }
            .map { "\"\($0.key)\":\"\($0.value)\"" }
            .joined(separator: ",")
        let toolJSON = d.tool.map { "\"\($0)\"" } ?? "null"
        return "{\"say\":\"\(d.say)\",\"tool\":\(toolJSON),\"args\":{\(args)}}"
    }

    /// URLSession 真传输。
    @Sendable public static func urlSessionTransport(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw ThinkingError.transportFailed("非 HTTP 响应")
        }
        return (data, http)
    }
}
