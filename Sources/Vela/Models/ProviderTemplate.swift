import Foundation
import Provider

/// 添加供应商时的模板:地址、拿 key 的网页、已知模型的参数。
/// 数字与地址 2026-12-23 对官方文档核过(docs.bigmodel.cn、api-docs.deepseek.com、openrouter.ai/docs、docs.ollama.com),
/// 核不到的不写,用 `ModelDefaults` 的保守值。没有 OpenAI 模板:它的新模型要 `max_completion_tokens`、不收 `temperature`,客户端还没支持
struct ProviderTemplate: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let address: String
    let keyPage: URL?
    /// 已知模型:窗口、输出上限、能否看图(seesImages 为 nil = 文档没写明)
    let known: [ListedModel]
    /// 第一次拿到清单时替用户勾上的(按这个次序排最前)
    var preselected: [String] = []

    static let custom = ProviderTemplate(id: "custom", name: "自定义", address: "", keyPage: nil, known: [])

    static let all: [ProviderTemplate] = [
        ProviderTemplate(id: "zhipu-coding", name: "智谱 Coding Plan", address: "https://open.bigmodel.cn/api/coding/paas/v4",
                         keyPage: URL(string: "https://bigmodel.cn/apikey/coding-plan-per"), known: [glm54(window: 512_000)] + glm,
                         preselected: ["glm-5.3-flash", "glm-5.4", "glm-5.3"]),
        ProviderTemplate(id: "zhipu", name: "智谱", address: ModelEndpoint.defaultText,
                         keyPage: URL(string: "https://bigmodel.cn/usercenter/proj-mgmt/apikeys"), known: [glm54(window: 1_000_000)] + glm),
        ProviderTemplate(id: "deepseek", name: "DeepSeek", address: "https://api.deepseek.com",
                         keyPage: URL(string: "https://platform.deepseek.com/api_keys"), known: [
                             ListedModel(id: "deepseek-flash", contextWindow: 1_048_576, maxOutputTokens: 393_216, seesImages: true),
                             ListedModel(id: "deepseek-v4-pro", contextWindow: 1_048_576, maxOutputTokens: 393_216, seesImages: false),
                         ]),
        ProviderTemplate(id: "openrouter", name: "OpenRouter", address: "https://openrouter.ai/api/v1",
                         keyPage: URL(string: "https://openrouter.ai/settings/keys"), known: []),
        ProviderTemplate(id: "ollama", name: "Ollama(本机)", address: "http://localhost:11434/v1", keyPage: nil, known: []),
        custom,
    ]

    /// 上下文 100 万;Coding Plan 的文档建议按 512000 设(2027-01-01 核)
    private static func glm54(window: Int) -> ListedModel {
        ListedModel(id: "glm-5.4", contextWindow: window, maxOutputTokens: 131_072, seesImages: true)
    }

    private static let glm = [
        ListedModel(id: "glm-5.3", contextWindow: 1_000_000, maxOutputTokens: 131_072, seesImages: false),
        ListedModel(id: "glm-5.3-flash", contextWindow: 1_000_000, maxOutputTokens: 131_072, seesImages: true),
        ListedModel(id: "glm-5.3-flashx", contextWindow: 1_000_000, maxOutputTokens: 131_072),
        ListedModel(id: "glm-5-turbo", contextWindow: 200_000, maxOutputTokens: 131_072, seesImages: false),
        ListedModel(id: "glm-4.6v", contextWindow: 128_000, maxOutputTokens: 32_768, seesImages: true),
        ListedModel(id: "glm-5v-turbo", contextWindow: 200_000, maxOutputTokens: 131_072, seesImages: true),
    ]

    /// 地址指向同一个接口的模板(自定义不算)
    static func matching(_ endpoint: ModelEndpoint) -> ProviderTemplate? {
        all.first { template in
            (try? ModelEndpoint.parse(template.address).get())?.requestURL == endpoint.requestURL
        }
    }
}

/// 接口与模板都没说时一个模型的参数
enum ModelDefaults {
    static let contextWindow = 128_000
    static let maxOutputTokens = 8_192
    private static let visionMarks = ["vision", "-vl", "vl-", "llava", "gpt-4o", "gemini", "claude-"]

    /// 能看图:接口给的 > 模板已知的 > 按名字 > 关。数字超出可设范围的收进范围
    static func entry(for id: String, listed: ListedModel? = nil, template: ProviderTemplate? = nil) -> ModelEntry {
        let known = template?.known.first { $0.id == id }
        let lower = id.lowercased()
        let window = listed?.contextWindow ?? known?.contextWindow ?? contextWindow
        let output = listed?.maxOutputTokens ?? known?.maxOutputTokens ?? maxOutputTokens
        return ModelEntry(
            id: id,
            seesImages: listed?.seesImages ?? known?.seesImages ?? visionMarks.contains { lower.contains($0) },
            contextWindow: window.clamped(to: ModelPreferences.contextWindowRange),
            maxOutputTokens: output.clamped(to: ModelPreferences.maxOutputTokensRange))
    }
}

private extension Int {
    func clamped(to range: ClosedRange<Int>) -> Int { Swift.min(Swift.max(self, range.lowerBound), range.upperBound) }
}
