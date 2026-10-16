import Foundation

// MARK: - Loop 对外事件(UI/CLI 订阅)

public enum LoopEvent: Sendable {
    case roundStarted(Int)
    case llmEvent(StreamEvent)
    case toolStarted(id: String, name: String, argumentsJSON: String)
    case toolFinished(id: String, name: String, result: ToolResult)
    case roundFinished(stopReason: StopReason, usage: TokenUsage?)
    case finished(finalText: String, rounds: Int, stoppedByRoundLimit: Bool)
}

/// agent loop 本体:请求 → 流式收集(文本 + 工具调用)→ 执行工具 → 结果回传 → 循环,
/// 直到模型给出 endTurn 或达到轮次上限。历史跨 run() 保留,支持多轮对话。
public actor AgentLoop {
    private let client: any LLMClient
    private let registry: ToolRegistry
    private let model: String
    private let system: String?
    private let maxTokens: Int
    private let maxRounds: Int
    private var history: [Message] = []

    public init(
        client: any LLMClient,
        registry: ToolRegistry,
        model: String,
        system: String? = nil,
        maxTokens: Int = 1024,
        maxRounds: Int = 8
    ) {
        self.client = client
        self.registry = registry
        self.model = model
        self.system = system
        self.maxTokens = maxTokens
        self.maxRounds = maxRounds
    }

    public var messages: [Message] { history }

    public func reset() {
        history.removeAll()
    }

    @discardableResult
    public func run(
        userInput: String,
        onEvent: @Sendable @escaping (LoopEvent) -> Void = { _ in }
    ) async throws -> String {
        history.append(.user(userInput))
        var lastText = ""

        for round in 1...maxRounds {
            onEvent(.roundStarted(round))
            let request = LLMRequest(
                model: model,
                system: system,
                messages: history,
                tools: registry.schemas,
                maxTokens: maxTokens
            )

            var text = ""
            var callOrder: [String] = []
            var namesById: [String: String] = [:]
            var argsById: [String: String] = [:]
            var stopReason: StopReason = .other("no-message-done")
            var usage: TokenUsage?

            for try await event in client.stream(request) {
                switch event {
                case .textDelta(let delta):
                    text += delta
                    onEvent(.llmEvent(event))
                case .toolCallStart(let id, let name):
                    if !callOrder.contains(id) { callOrder.append(id) }
                    namesById[id] = name
                    argsById[id] = argsById[id] ?? ""
                    onEvent(.llmEvent(event))
                case .toolCallDelta(let id, let fragment):
                    if !callOrder.contains(id) { callOrder.append(id) }
                    argsById[id, default: ""] += fragment
                    onEvent(.llmEvent(event))
                case .thinkingDelta:
                    onEvent(.llmEvent(event))  // 思考文本只透传给 UI,不进最终回答
                case .messageDone(let reason, let u):
                    stopReason = reason
                    usage = u ?? usage
                }
            }

            // 记录 assistant 回合(文本 + 工具调用)
            var assistantBlocks: [ContentBlock] = []
            if !text.isEmpty { assistantBlocks.append(.text(text)) }
            for id in callOrder {
                assistantBlocks.append(.toolCall(id: id, name: namesById[id] ?? "", argumentsJSON: argsById[id] ?? "{}"))
            }
            if !assistantBlocks.isEmpty {
                history.append(Message(role: .assistant, blocks: assistantBlocks))
            }
            if !text.isEmpty { lastText = text }

            // 工具分支:逐个执行,全部结果合成一条 user 消息回传(Anthropic 语义;OpenAI 适配器自行拆 role=tool)
            let wantsTools: Bool
            if case .toolUse = stopReason { wantsTools = true } else { wantsTools = !callOrder.isEmpty && text.isEmpty && stopReason != .endTurn }

            if wantsTools, !callOrder.isEmpty {
                var resultBlocks: [ContentBlock] = []
                for id in callOrder {
                    let name = namesById[id] ?? ""
                    let argumentsJSON = argsById[id] ?? "{}"
                    onEvent(.toolStarted(id: id, name: name, argumentsJSON: argumentsJSON))

                    let result: ToolResult
                    if let tool = registry.tool(named: name) {
                        do {
                            result = try await tool.execute(argumentsJSON: argumentsJSON)
                        } catch {
                            result = ToolResult(output: "tool error: \(error.localizedDescription)", isError: true)
                        }
                    } else {
                        result = ToolResult(output: "unknown tool: \(name)", isError: true)
                    }

                    onEvent(.toolFinished(id: id, name: name, result: result))
                    resultBlocks.append(.toolResult(id: id, name: name, content: result.output, isError: result.isError))
                }
                history.append(Message(role: .user, blocks: resultBlocks))
                onEvent(.roundFinished(stopReason: stopReason, usage: usage))
                continue
            }

            // 终局:模型不再要工具
            onEvent(.roundFinished(stopReason: stopReason, usage: usage))
            onEvent(.finished(finalText: lastText, rounds: round, stoppedByRoundLimit: false))
            return lastText
        }

        onEvent(.finished(finalText: lastText, rounds: maxRounds, stoppedByRoundLimit: true))
        return lastText
    }
}
