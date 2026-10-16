import AgentCore
import Foundation

// MARK: - CLI:agent-loop spike 的驱动器
// 用法:
//   swift run agent-cli --provider mock --prompt "现在几点?读一下 AGENTS.md"
//   swift run agent-cli --preset glm --prompt "现在几点?"
//   swift run agent-cli --provider anthropic --model claude-sonnet-4-5 --prompt "..."
// 密钥从环境变量读:ANTHROPIC_API_KEY / OPENAI_API_KEY / ZAI_API_KEY / GLM_API_KEY / ZHIPU_API_KEY

let dim = "\u{001B}[2m"
let cyan = "\u{001B}[36m"
let yellow = "\u{001B}[33m"
let reset = "\u{001B}[0m"

var provider = "mock"
var preset = ""
var model = ""
var baseURLText = ""
var apiKeyEnv = ""
var prompt = ""
var system = "你是运行在 macOS 上的语音助手代理,可以调用工具完成用户的任务。回答使用中文,简洁。"

var args = Array(CommandLine.arguments.dropFirst())
while let arg = args.first {
    args.removeFirst()
    func value() -> String {
        args.isEmpty ? "" : args.removeFirst()
    }
    switch arg {
    case "--provider": provider = value()
    case "--preset": preset = value()
    case "--model": model = value()
    case "--base-url": baseURLText = value()
    case "--key-env": apiKeyEnv = value()
    case "--prompt", "-p": prompt = value()
    case "--system": system = value()
    default: prompt = arg
    }
}

if prompt.isEmpty {
    prompt = "现在几点?顺便读一下 AGENTS.md 开头,告诉我这个仓库是干嘛的。"
}

// MARK: 密钥解析:--key-env 指定,否则按 provider 依次尝试常见变量名

func firstEnvKey(_ names: [String]) -> String? {
    for name in names {
        if let v = ProcessInfo.processInfo.environment[name], !v.isEmpty { return v }
    }
    return nil
}

// MARK: 客户端装配

let client: any LLMClient
let resolvedModel: String

switch preset {
case "glm":
    // GLM 编程套餐(调研核实):key 只能走专用端点;OpenAI 协议 coding 端点最稳。
    // 套餐模型:glm-5.3(纯文本)/ glm-5.3-flash(视觉,截图用);旧名自动路由。
    provider = "openai"
    if baseURLText.isEmpty { baseURLText = "https://api.z.ai/api/coding/paas/v4" }
    if model.isEmpty { model = "glm-5.3" }
    if apiKeyEnv.isEmpty { apiKeyEnv = "ZAI_API_KEY" }
case "glm-anthropic":
    // Anthropic 兼容端点(套餐 key 是否计额度有官方表述张力,实测为准)
    provider = "anthropic"
    if baseURLText.isEmpty { baseURLText = "https://api.z.ai/api/anthropic" }
    if model.isEmpty { model = "glm-5.3" }
    if apiKeyEnv.isEmpty { apiKeyEnv = "ZAI_API_KEY" }
default:
    break
}

switch provider {
case "mock":
    client = MockClient()
    resolvedModel = "mock"
case "anthropic":
    let base = baseURLText.isEmpty ? "https://api.anthropic.com" : baseURLText
    let envNames = apiKeyEnv.isEmpty ? ["ANTHROPIC_API_KEY", "ZAI_API_KEY", "GLM_API_KEY"] : [apiKeyEnv]
    guard let key = firstEnvKey(envNames) else {
        FileHandle.standardError.write("缺少 API key:请 export \(envNames.joined(separator: " / "))\n".data(using: .utf8)!)
        exit(2)
    }
    client = AnthropicClient(
        name: base.contains("z.ai") || base.contains("bigmodel") ? "glm-anthropic" : "anthropic",
        baseURL: URL(string: base)!,
        apiKey: key
    )
    resolvedModel = model.isEmpty ? "claude-sonnet-4-5" : model
case "openai":
    let base = baseURLText.isEmpty ? "https://api.openai.com/v1" : baseURLText
    let envNames = apiKeyEnv.isEmpty ? ["OPENAI_API_KEY", "GLM_API_KEY", "ZHIPU_API_KEY"] : [apiKeyEnv]
    guard let key = firstEnvKey(envNames) else {
        FileHandle.standardError.write("缺少 API key:请 export \(envNames.joined(separator: " / "))\n".data(using: .utf8)!)
        exit(2)
    }
    let isGLM = base.contains("z.ai") || base.contains("bigmodel")
    client = OpenAICompatibleClient(
        name: isGLM ? "glm-openai" : "openai-compatible",
        baseURL: URL(string: base)!,
        apiKey: key,
        toolStream: isGLM
    )
    resolvedModel = model.isEmpty ? "gpt-4o-mini" : model
default:
    FileHandle.standardError.write("未知 provider: \(provider)(mock / anthropic / openai)\n".data(using: .utf8)!)
    exit(2)
}

// MARK: 演示工具(真实 VoiceOS 里这些会换成 读屏/注入/开App 等适配器)

struct NowTool: AgentTool {
    let schema = ToolSchema(
        name: "now",
        description: "获取当前时间",
        parametersJSON: """
        {"type":"object","properties":{"format":{"type":"string","enum":["iso","readable"],"description":"输出格式"}},"required":[]}
        """
    )
    func execute(argumentsJSON: String) async throws -> ToolResult {
        let args = SSE.parseJSONObject(argumentsJSON)
        let format = args["format"] as? String ?? "readable"
        let now = Date()
        if format == "iso" {
            let f = ISO8601DateFormatter()
            return ToolResult(output: f.string(from: now))
        }
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateStyle = .full
        f.timeStyle = .medium
        return ToolResult(output: f.string(from: now))
    }
}

struct ReadFileTool: AgentTool {
    let schema = ToolSchema(
        name: "read_file",
        description: "读取本地文本文件内容(最多 2000 字符)",
        parametersJSON: """
        {"type":"object","properties":{"path":{"type":"string","description":"文件绝对路径"}},"required":["path"]}
        """
    )
    func execute(argumentsJSON: String) async throws -> ToolResult {
        let args = SSE.parseJSONObject(argumentsJSON)
        guard let path = args["path"] as? String else {
            return ToolResult(output: "缺少 path 参数", isError: true)
        }
        do {
            let text = try String(contentsOfFile: path, encoding: .utf8)
            return ToolResult(output: String(text.prefix(2000)))
        } catch {
            return ToolResult(output: "读取失败: \(error.localizedDescription)", isError: true)
        }
    }
}

struct ListDirTool: AgentTool {
    let schema = ToolSchema(
        name: "list_dir",
        description: "列出目录下的条目名",
        parametersJSON: """
        {"type":"object","properties":{"path":{"type":"string"}},"required":["path"]}
        """
    )
    func execute(argumentsJSON: String) async throws -> ToolResult {
        let args = SSE.parseJSONObject(argumentsJSON)
        guard let path = args["path"] as? String else {
            return ToolResult(output: "缺少 path 参数", isError: true)
        }
        do {
            let names = try FileManager.default.contentsOfDirectory(atPath: path)
            return ToolResult(output: names.joined(separator: "\n"))
        } catch {
            return ToolResult(output: "列目录失败: \(error.localizedDescription)", isError: true)
        }
    }
}

// MARK: 跑 loop

print("\(dim)client=\(client.name) model=\(resolvedModel)\(reset)")
let loop = AgentLoop(
    client: client,
    registry: ToolRegistry([NowTool(), ReadFileTool(), ListDirTool()]),
    model: resolvedModel,
    system: system,
    maxTokens: 1024,
    maxRounds: 8
)

final class ConsolePrinter: @unchecked Sendable {
    private let lock = NSLock()
    private var printedText = false

    func handle(_ event: LoopEvent) {
        lock.lock(); defer { lock.unlock() }
        switch event {
        case .roundStarted(let round):
            if round > 1 { print() }
            print("\(dim)── 轮次 \(round) ──\(reset)")
        case .llmEvent(.textDelta(let delta)):
            print(delta, terminator: "")
            fflush(stdout)
            printedText = true
        case .llmEvent(.thinkingDelta(let delta)):
            print("\(dim)\(delta)\(reset)", terminator: "")
            fflush(stdout)
        case .llmEvent:
            break
        case .toolStarted(_, let name, let argumentsJSON):
            if printedText { print(); printedText = false }
            print("\(cyan)🔧 \(name)(\(argumentsJSON))\(reset)")
        case .toolFinished(_, let name, let result):
            let preview = result.output.replacingOccurrences(of: "\n", with: "⏎").prefix(200)
            print("\(dim)↳ \(result.isError ? "错误: " : "")\(preview)\(reset)")
        case .roundFinished(let stopReason, let usage):
            if let usage, let input = usage.inputTokens, let output = usage.outputTokens {
                print("\(dim)[stop=\(stopReason) tokens ↑\(input) ↓\(output)]\(reset)")
            }
        case .finished(_, let rounds, let stoppedByRoundLimit):
            if stoppedByRoundLimit {
                print("\(yellow)⚠️ 达到轮次上限(\(rounds)),提前收束\(reset)")
            }
        }
    }
}

let printer = ConsolePrinter()
let finalText: String = try await loop.run(userInput: prompt) { printer.handle($0) }
print()
print("\(dim)── 完成,最终回答(见上)──\(reset)")
_ = finalText
