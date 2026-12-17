import Foundation

/// 模型运行时配置(工单 10):UserDefaults 键 + 内置默认,设置页写、组装层读。
/// 思考强度每次请求现读,改了即时生效;其余改动重启 Vela 生效(模型实例随 AppEnvironment 常驻)。
enum ModelPreferences {

    static let brainKey = "vela.model.brain"
    static let effortKey = "vela.model.reasoningEffort"
    static let multimodalKey = "vela.model.multimodal"
    static let visionKey = "vela.model.vision"
    /// 决策模型的上下文窗口(token);设置页暂不露出,需要时 `defaults write` 覆盖这个键。
    /// 只在启动时读一次(压缩器随 AppEnvironment 常驻):换决策模型或 defaults write 之后要重启 Vela 才生效
    static let contextWindowKey = "vela.model.contextWindow"
    /// 单次输出上限(token,请求里的 `max_tokens`;ADR-0026 4.2):原先写死 2048。设置页的控件等 ADR-0026 批次乙
    static let maxOutputTokensKey = "vela.model.maxOutputTokens"
    /// 保留式思考(ADR-0026 第 5 节):开了模型请求里带 `thinking.clear_thinking: false`。默认不开——开不开等探针;设置页还没有这一项,需要时 `defaults write vela.model.preserveThinking -bool true`
    static let preserveThinkingKey = "vela.model.preserveThinking"

    /// 用户拍板(2026-10-21):决策模型默认 glm-5.3-flash;设置页可改。
    static let defaultBrain = "glm-5.3-flash"
    /// glm-5.x 不能关思考,只能调强度(实测 HTTP 400);low = 单步 GUI 决策够用
    static let defaultEffort = "low"
    static let defaultVision = "glm-5.3-flash"
    /// 上下文窗口默认 128000:保守值(没核实 glm-5.3 系列的确切窗口,宁小勿大——偏小只会早一点瘦身,
    /// 偏大则可能先撞接口的「上下文超长」)。记账按它的 80% 触发压缩(ADR-0024 4.8 第 3 条)
    static let defaultContextWindow = 128_000
    /// 单次输出上限默认 32768(ADR-0026 4.2):智谱 glm-5.3 系列最大输出 128K(思考的 token 算不算在里面还没核实,ADR-0026 第 2 节);再大就在模型页改
    static let defaultMaxOutputTokens = 32_768

    /// 决策模型名(空串回落默认)。
    static var brainModel: String {
        let value = UserDefaults.standard.string(forKey: brainKey) ?? defaultBrain
        return value.isEmpty ? defaultBrain : value
    }

    /// 思考强度的可选值(设置页与对话窗口的 /effort 共用)
    static let effortLevels = ["low", "high", "max"]

    /// 思考强度 low | high | max(非法值回落 low)。
    static var reasoningEffort: String {
        let value = UserDefaults.standard.string(forKey: effortKey) ?? defaultEffort
        return effortLevels.contains(value) ? value : defaultEffort
    }

    /// 多模态开关:关 = 不装视觉模型,look 工具从目录摘除(纯文本决策)。
    static var multimodal: Bool {
        UserDefaults.standard.object(forKey: multimodalKey) == nil ? true : UserDefaults.standard.bool(forKey: multimodalKey)
    }

    /// 决策模型的上下文窗口(未设置或不是正数时回落默认)。
    static var contextWindow: Int {
        let value = UserDefaults.standard.integer(forKey: contextWindowKey)
        return value > 0 ? value : defaultContextWindow
    }

    /// 单次输出上限(token;未设置或不是正数时回落默认)。决策、视觉与压缩写检查点的请求都用它
    static var maxOutputTokens: Int {
        let value = UserDefaults.standard.integer(forKey: maxOutputTokensKey)
        return value > 0 ? value : defaultMaxOutputTokens
    }

    /// 保留式思考开不开(未设置时是关)
    static var preservesThinking: Bool {
        UserDefaults.standard.object(forKey: preserveThinkingKey) == nil ? false : UserDefaults.standard.bool(forKey: preserveThinkingKey)
    }

    /// 视觉模型名(多模态开时用;空串回落默认)。
    static var visionModel: String {
        let value = UserDefaults.standard.string(forKey: visionKey) ?? defaultVision
        return value.isEmpty ? defaultVision : value
    }
}
