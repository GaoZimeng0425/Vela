import Foundation
import ScreenContext

/// GLM 直连大脑(ADR-0004 LLM 原生回路;**原生 tool-use**,ADR-0010 本意)。
///
/// 模型策略:带截图 → 视觉模型(glm-5.3-flash);无截图 → 文本(glm-5.3)。
/// 决策协议 = provider 原生 tool_calls(finish_reason=="tool_calls");
/// 多轮回放 = assistant(tool_calls 原样) + tool(结果,带 tool_call_id),
/// 最新截图挂**最后一条** user 消息(时序线性,评审 I2 修正)。
/// 传输层 `Transporting` 可注入:真实现 URLSession,单测喂固定响应。
public struct GLMThinking: Thinking {
    /// 一次 HTTP 往返的抽象(注入点)。
    public typealias Transporting = @Sendable (_ request: URLRequest) async throws -> (Data, HTTPURLResponse)

    public struct Config: Sendable {
        public let apiKey: String
        public var textModel: String = "glm-5.3"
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
    /// 工具目录(原生 tools 数组的原料;组装层从 ToolRegistry 映射)
    private let toolSpecs: [ToolSpec]

    public init(config: Config, tools: [ToolSpec], transport: @escaping Transporting = Self.urlSessionTransport) {
        self.config = config
        self.toolSpecs = tools
        self.transport = transport
    }

    public func decide(transcript: String, turns: [AgentTurn] = [], context: ContextPack) async throws -> AgentDecision {
        let request = try buildRequest(transcript: transcript, turns: turns, context: context, model: model(for: context))
        // 传输失败/5xx 重试一次(网络抖动不该夭折多步任务)
        let data: Data
        do {
            let (first, _) = try await call(request)
            data = first
        } catch {
            let (second, _) = try await call(request)
            data = second
        }
        guard let decision = try Self.parse(data) else {
            let tail = Self.contentText(of: data).map { "(正文尾 60 字:\(String($0.suffix(60))))" } ?? "(无正文)"
            throw ThinkingError.badResponse("决策解析失败 \(tail)")
        }
        return decision
    }

    // MARK: - 请求构造

    private func model(for context: ContextPack) -> String {
        context.screenshotJPEG == nil ? config.textModel : config.visionModel
    }

    func buildRequest(transcript: String, turns: [AgentTurn], context: ContextPack, model: String) throws -> URLRequest {
        var request = URLRequest(url: config.baseURL)
        request.httpMethod = "POST"
        request.timeoutInterval = config.timeout
        request.setValue("Bearer \(config.apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        let meta = "前台应用:\(context.frontmostApp);窗口:\(context.windowTitle.isEmpty ? "(无)" : context.windowTitle)"
        let system = """
        你是 macOS 语音助手 Vela 的大脑。用户对着麦克风说了一句话,你通过调用工具操控电脑完成任务。
        规则:每轮只决定**下一个**动作(返回一个工具调用);工具结果会回喂给你;
        每轮收到最新屏幕截图——先对照它确认上一步是否达到预期,再决定下一步;
        全部完成或无需工具时,直接用一句中文收口总结(不调用工具)。
        能一步完成就不要拆成多步。
        """

        // 消息时序线性:首轮 user(指令) → 逐轮 assistant(tool_calls)+tool(结果)
        // → 最后一条 user(最新截图+继续/收口提示)
        var messages: [[String: Any]] = [["role": "system", "content": system]]
        if turns.isEmpty {
            messages.append(Self.userMessage(text: "用户说:「\(transcript)」\n\(meta)", jpeg: context.screenshotJPEG))
        } else {
            messages.append(["role": "user", "content": "用户说:「\(transcript)」"])
            for turn in turns {
                switch turn {
                case .decision(let d):
                    messages.append(Self.replayAssistant(d))
                case .toolResult(let tool, let ok, let detail, let callID):
                    let outcome = ok ? "成功" : "失败"
                    messages.append([
                        "role": "tool",
                        "tool_call_id": callID ?? "",
                        "content": "工具 \(tool) 执行\(outcome):\(detail)",
                    ])
                }
            }
            messages.append(Self.userMessage(
                text: "以上动作已执行,屏幕可能已变化。当前最新截图与上下文(\(meta))。继续决定下一个动作,或直接收口总结。",
                jpeg: context.screenshotJPEG))
        }

        let body: [String: Any] = [
            "model": model,
            "messages": messages,
            "tools": Self.toolsArray(toolSpecs),
            "temperature": 0.2,
            "max_tokens": 2048,
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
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

    /// assistant 回放:原生形状(content + tool_calls 原样,带 id)。
    static func replayAssistant(_ d: AgentDecision) -> [String: Any] {
        guard let tool = d.tool else {
            return ["role": "assistant", "content": d.say]
        }
        let argsJSON = Self.encodeArgs(d.args)
        let call: [String: Any] = [
            "id": d.callID ?? "",
            "type": "function",
            "function": ["name": tool, "arguments": argsJSON],
        ]
        return [
            "role": "assistant",
            "content": d.say.isEmpty ? nil : d.say,
            "tool_calls": [call],
        ]
    }

    /// 参数排序稳定的 JSON(回放/测试用)。
    static func encodeArgs(_ args: [String: String]) -> String {
        let pairs = args.sorted { $0.key < $1.key }.map { "\"\($0.key)\":\"\($0.value)\"" }
        return "{\(pairs.joined(separator: ","))}"
    }

    /// [ToolSpec] → OpenAI 风格 tools 数组。
    static func toolsArray(_ specs: [ToolSpec]) -> [[String: Any]] {
        specs.map { spec in
            var properties: [String: Any] = [:]
            var required: [String] = []
            for p in spec.parameters {
                properties[p.name] = ["type": p.type, "description": p.description]
                if p.required { required.append(p.name) }
            }
            return [
                "type": "function",
                "function": [
                    "name": spec.name,
                    "description": spec.description,
                    "parameters": ["type": "object", "properties": properties, "required": required],
                ] as [String: Any],
            ]
        }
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

    /// 解析:tool_calls → 动作决策;否则 content → 收口对话。
    static func parse(_ data: Data) throws -> AgentDecision? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = obj["choices"] as? [[String: Any]],
              let message = choices.first?["message"] as? [String: Any]
        else { return nil }
        let content = message["content"] as? String

        if let calls = message["tool_calls"] as? [[String: Any]],
           let first = calls.first,
           let function = first["function"] as? [String: Any],
           let name = function["name"] as? String {
            let argumentsRaw = function["arguments"] as? String ?? "{}"
            let args = (try? JSONSerialization.jsonObject(with: Data(argumentsRaw.utf8)) as? [String: Any])?
                .compactMapValues { "\($0)" } ?? [:]
            let id = first["id"] as? String
            let say = (content?.isEmpty ?? true) ? "执行 \(name)" : (content ?? "")
            return AgentDecision(say: say, tool: name, args: args, callID: id)
        }

        guard let content, !content.isEmpty else { return nil }
        return AgentDecision(say: content)
    }

    /// 取 `choices[0].message.content`(诊断用)。
    static func contentText(of data: Data) -> String? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = obj["choices"] as? [[String: Any]],
              let message = choices.first?["message"] as? [String: Any]
        else { return nil }
        return message["content"] as? String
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
            let parts = trimmed.split(separator: "=", maxSplits: 1)
            guard parts.count == 2 else { continue }
            var value = parts[1].trimmingCharacters(in: .whitespaces)
            value = value.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
            if !value.isEmpty { return value }
        }
        return nil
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
