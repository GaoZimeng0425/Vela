import AgentCore
import Foundation
import Provider

/// 应用启动时把模型这一段接起来:读配置(或搬家)、定 MCP 用的 key、建现用模型,再交出转发对象、看图工具的门与设置页数据。
/// `AppEnvironment` 只从这里拿,接线错了单测看得出
struct ModelAssembly {
    let store: ModelConfigStore
    let keys: ModelKeyResolver
    let runtime: ModelRuntime
    /// 配置读坏或没存下
    let configProblem: String?
    /// `mcp.json` 的 `${ZAI_API_KEY}`:默认来源上第一个有 key 的供应商,没有再用旧条目 / 环境变量
    let zaiKey: String?

    init(defaults: UserDefaults, keys: ModelKeyResolver,
         transport: @escaping OpenAICompatibleClient.Transporting = OpenAICompatibleClient.urlSessionTransport,
         watch: @escaping @Sendable (String) -> Void,
         wrapping: @escaping @Sendable (any LanguageModel) -> any LanguageModel) {
        self.keys = keys
        store = ModelConfigStore(defaults: defaults)
        let fallback = keys.resolve(.default).key
        let launched = store.loadAtLaunch(hasDefaultKey: fallback != nil)
        configProblem = launched.problem
        let own = launched.config.providers.lazy
            .filter { $0.endpoint?.origin == ModelEndpoint.default.origin }
            .compactMap { provider in provider.endpoint.flatMap { keys.resolve($0, provider: provider.keyID).key } }
            .first
        zaiKey = own ?? fallback
        // Vela 自己用的密钥没在对话里出现过,认不出来:先盯着,哪天从命令输出里冒出来照样换掉
        [fallback, zaiKey].compactMap { $0 }.forEach(watch)
        runtime = ModelRuntime(config: launched.config, keys: keys, transport: transport, watch: watch, wrapping: wrapping)
    }

    var brain: any LanguageModel { runtime.brain }
    var vision: any LanguageModel { runtime.vision }
    var decisionModelName: String? { runtime.decisionModelName }
    var decisionUsesZhipu: Bool { runtime.decisionUsesZhipu }
    var contextWindow: Int { runtime.contextWindow }
    var problems: [String] { [configProblem].compactMap { $0 } + runtime.problems }

    /// 没有能看图的模型时,看图的工具从目录里拿掉
    func gated(_ tools: any ToolExecuting) -> any ToolExecuting {
        VisionGatedTools(inner: tools) { [runtime] in runtime.hasVision }
    }

    /// 设置页:存下就换上,下一次请求用新的客户端;换完喊一声,界面上的窗口大小与模型名跟着换
    @MainActor
    func settings(announce: @escaping (String) -> Void,
                  changed: @escaping (ModelRuntime) -> Void) -> ModelSettingsModel {
        ModelSettingsModel(store: store, keys: keys, problem: configProblem) { [runtime] config in
            runtime.apply(config).forEach(announce)
            changed(runtime)
        }
    }
}
