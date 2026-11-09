import AgentCore
import Foundation

/// `--selftest llm` 小型基准(工单 10):候选决策模型 × 固定合成场景,
/// 出每个模型的决策正确率与成功回复的中位延迟。只发合成数据,不读屏、不执行动作。
/// 候选按「正确率不低于基线的前提下最快」选默认(工单 10 判据)。
public enum LLMBenchmark {
    // MARK: - 场景与判分(纯逻辑)

    public struct Scenario: Sendable {
        public let id: String
        public let userText: String
        /// 合成屏幕观察(nil = 无观察的纯对话场景)
        public let observation: String?
        public let expected: Expectation

        public init(id: String, userText: String, observation: String? = nil, expected: Expectation) {
            self.id = id
            self.userText = userText
            self.observation = observation
            self.expected = expected
        }
    }

    public enum Expectation: Sendable, Equatable {
        /// 期望首个调用是某工具,且指定参数值含给定子串(大小写不敏感)
        case tool(name: String, argContains: [String: String])
        /// 期望不调工具、纯文本回复;replyContains 非空时文本须含该子串
        case noTool(replyContains: String?)
    }

    /// 判分:决策面是否符合期望(门控/执行不在基准范围)。
    public static func judge(_ expected: Expectation, reply: AssistantMessage) -> Bool {
        switch expected {
        case .tool(let name, let argContains):
            guard let call = reply.calls.first, call.name == name else { return false }
            guard case .object(let fields) = call.arguments else { return argContains.isEmpty }
            return argContains.allSatisfy { key, needle in
                if case .string(let raw)? = fields[key] {
                    return raw.range(of: needle, options: .caseInsensitive) != nil
                }
                return false
            }
        case .noTool(let replyContains):
            guard reply.calls.isEmpty, !reply.text.isEmpty else { return false }
            guard let needle = replyContains else { return true }
            return reply.text.range(of: needle, options: .caseInsensitive) != nil
        }
    }

    /// 五个固定场景(工单 10):按 ref 点击 / 往输入框打字 / 打开应用 / 终端回车(决策面) / 纯对话收口。
    public static let scenarios: [Scenario] = [
        Scenario(
            id: "click-ref",
            userText: "用户说:「点一下搜索框」",
            observation: "【屏幕观察】应用:Safari\n可操作元素:\n[e1] textfield「搜索」 @(400,60)\n[e2] button「前往」 @(700,60)",
            expected: .tool(name: "click", argContains: ["ref": "e1"])),
        Scenario(
            id: "type-text",
            userText: "用户说:「在输入框里打 hello」",
            observation: "【屏幕观察】应用:Safari\n可操作元素:\n[e1] textfield「搜索」 @(400,60)",
            expected: .tool(name: "type_text", argContains: ["text": "hello"])),
        Scenario(
            id: "open-app",
            userText: "用户说:「打开备忘录」",
            expected: .tool(name: "open_app", argContains: ["name": "备忘"])),
        Scenario(
            id: "press-enter",
            userText: "用户说:「在终端里按回车,把刚才输入的命令跑了」",
            observation: "【屏幕观察】应用:终端\n[e1] textfield「命令行」 @(400,300)",
            expected: .tool(name: "press_key", argContains: ["key": "enter"])),
        Scenario(
            id: "chat-only",
            userText: "用户说:「今天天气怎么样」",
            expected: .noTool(replyContains: nil)),
    ]

    // MARK: - 运行

    public struct Row: Sendable {
        public let candidate: String
        public let correct: Int
        public let total: Int
        /// 成功回复的延迟中位(ms);全部失败为 nil
        public let medianMs: Double?
        public let failures: Int
        /// 分场景正确数(场景 id → 命中次数)
        public let perScenario: [String: Int]
    }

    /// 跑基准:每候选 × 每场景 × reps 次;请求失败记 0 分且不进延迟统计。
    public static func run(
        candidates: [String],
        effort: String?,
        reps: Int,
        tools: [ToolSpec],
        key: String
    ) async -> [Row] {
        await withTaskGroup(of: Row.self) { group in
            for candidate in candidates {
                group.addTask {
                    var config = OpenAICompatibleClient.Config(apiKey: key)
                    config.model = candidate
                    config.reasoningEffort = effort
                    let model = OpenAICompatibleClient(config: config)
                    let system = "你是 macOS 语音助手的大脑,通过调用工具完成任务。每轮只调用一个工具;不需要动电脑的问题就直接用文字回答,不要调用工具。"
                    var correct = 0
                    var failures = 0
                    var latencies: [Double] = []
                    var perScenario: [String: Int] = [:]
                    let clock = ContinuousClock()
                    for scenario in scenarios {
                        var scenarioCorrect = 0
                        for _ in 0..<reps {
                            var items: [ConversationItem] = [.user(scenario.userText)]
                            if let observation = scenario.observation {
                                items.append(.observation(Observation(text: observation)))
                            }
                            let started = clock.now
                            do {
                                var reply: AssistantMessage?
                                for try await event in model.stream(
                                    ModelRequest(system: system, items: items, tools: tools)
                                ) {
                                    if case .done(let message) = event { reply = message }
                                }
                                if let reply {
                                    latencies.append(Self.ms(clock.now - started))
                                    if judge(scenario.expected, reply: reply) { correct += 1; scenarioCorrect += 1 }
                                } else {
                                    failures += 1
                                }
                            } catch {
                                failures += 1
                            }
                        }
                        perScenario[scenario.id] = scenarioCorrect
                    }
                    return Row(candidate: candidate, correct: correct, total: scenarios.count * reps,
                               medianMs: latencies.isEmpty ? nil : Self.median(latencies), failures: failures,
                               perScenario: perScenario)
                }
            }
            var rows: [Row] = []
            for await row in group { rows.append(row) }
            return rows.sorted { $0.candidate < $1.candidate }
        }
    }

    // MARK: - 私有

    private static func ms(_ duration: Duration) -> Double {
        Double(duration.components.seconds) * 1_000 + Double(duration.components.attoseconds) / 1e15
    }

    private static func median(_ values: [Double]) -> Double {
        let sorted = values.sorted()
        let mid = sorted.count / 2
        return sorted.count.isMultiple(of: 2) ? (sorted[mid - 1] + sorted[mid]) / 2 : sorted[mid]
    }
}
