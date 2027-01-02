import Foundation
import Provider

/// 模型运行时配置(工单 10):UserDefaults 键 + 内置默认,设置页写、组装层读。
/// 供应商与选了哪个模型在 `ModelConfigStore`;这里只剩跨模型的几项。下面带「旧键」的只在搬家时读(`ModelMigration`)。
enum ModelPreferences {
    static let brainKey = "vela.model.brain"
    static let effortKey = "vela.model.reasoningEffort"
    static let multimodalKey = "vela.model.multimodal"
    static let visionKey = "vela.model.vision"
    /// 决策模型的接口地址(用户输入的原文;空 = 默认智谱地址)。key 不在这里,按来源存钥匙串
    static let endpointKey = "vela.model.endpoint"
    /// 视觉模型的接口地址(空 = 与决策模型相同)
    static let visionEndpointKey = "vela.model.visionEndpoint"
    /// 决策模型能看图:开了带图的请求、look、read_image 都用决策模型
    static let brainSeesImagesKey = "vela.model.brainSeesImages"
    /// 旧键:原先全局一项的上下文窗口
    static let contextWindowKey = "vela.model.contextWindow"
    /// 旧键:原先全局一项的单次输出上限
    static let maxOutputTokensKey = "vela.model.maxOutputTokens"
    /// 保留式思考(ADR-0026 第 5 节):开了模型请求里带 `thinking.clear_thinking: false`。默认不开;设置页没有这一项——
    /// 思考回传开着时它会跟着开,要单独开时 `defaults write vela.model.preserveThinking -bool true`
    static let preserveThinkingKey = "vela.model.preserveThinking"
    /// 思考回传(ADR-0026 第 5 节):开了每次请求把模型之前想过的内容原样带回。模型页「高级」里可改;每次请求现读,切了立即生效
    static let carryReasoningKey = "vela.model.carryReasoning"

    /// 用户拍板(2026-10-21):决策模型默认 glm-5.3-flash(搬家时旧设置没填名字就是它)。
    static let defaultBrain = "glm-5.3-flash"
    /// glm-5.x 不能关思考,只能调强度(实测 HTTP 400);low = 单步 GUI 决策够用
    static let defaultEffort = "low"
    /// 思考回传默认开(2026-12-18 用户定):固定任务集的对照在出厂档的思考力度下看不出好坏,几种历史形状接口都收下;
    /// 带回去的思考占输入的 0.56%,不到 1%(对照里开着回传的 40 次合计:思考 3,101 token,输入 552,168;ADR-0026 第 5 节)
    static let defaultCarryReasoning = true
    static let defaultVision = "glm-5.3-flash"
    /// 上下文窗口默认 100 万:glm-5.3-flash 是 100 万(用户拍板 2026-12-16,ADR-0026 第 1 节第 2 条)。
    /// 原先写 128000 是没核实的保守值。记账达到它的 80% 触发压缩(ADR-0024 4.8 第 3 条)
    static let defaultContextWindow = 1_000_000
    /// 单次输出上限默认 32768(ADR-0026 4.2):智谱 glm-5.3 系列最大输出 128K(思考的 token 算不算在里面还没核实,ADR-0026 第 2 节)
    static let defaultMaxOutputTokens = 32_768
    /// 每个模型两项数字的范围(ADR-0026 第 3 节,批次二·乙实施定):窗口下限给最小的可用窗口(8 千),
    /// 上限给到 400 万(比现役模型的最大窗口高一个量级);单次输出 256 起、到 131072(glm-5.3 系列最大输出 128K)。
    /// 范围外不落盘:离谱的数会原样发 `max_tokens`,由端点拒掉(批次一实施记录)
    static let contextWindowRange = 8_000...4_000_000
    static let maxOutputTokensRange = 256...131_072

    /// 思考强度的可选值(设置页与对话窗口的 /effort 共用)
    static let effortLevels = ["low", "high", "max"]

    /// 思考强度 low | high | max(非法值回落 low)。
    static var reasoningEffort: String { reasoningEffort(in: .standard) }

    static let effortChosen = Notification.Name("vela.effortChosen")

    /// 在对话里改强度(/effort、输入框、手机):先告诉模型这一层(main.json 写死了的要临时盖住),再存全局那一项
    static func chooseEffort(_ level: String, in defaults: UserDefaults) {
        NotificationCenter.default.post(name: effortChosen, object: defaults, userInfo: ["level": level])
        defaults.set(level, forKey: effortKey)
    }

    static func reasoningEffort(in defaults: UserDefaults) -> String {
        let value = defaults.string(forKey: effortKey) ?? defaultEffort
        return effortLevels.contains(value) ? value : defaultEffort
    }

    /// 没设置过时的默认:多模态开着且决策模型与视觉模型同名(与加这个开关之前的行为一致)
    static func defaultBrainSeesImages(multimodal: Bool, brain: String, vision: String?) -> Bool {
        multimodal && brain == vision
    }

    /// 实际会用的视觉模型名;nil = 没有视觉模型。没填过时默认名只给智谱:视觉请求实际去的是别家时,不能把智谱的模型名发过去
    static func effectiveVisionModel(stored: String, visionEndpointText: String, brainEndpoint: ModelEndpoint?) -> String? {
        if !stored.isEmpty { return stored }
        let own = visionEndpointText.trimmingCharacters(in: .whitespacesAndNewlines)
        let target = own.isEmpty ? brainEndpoint : try? ModelEndpoint.parse(own).get()
        return target?.isGLM == false ? nil : defaultVision
    }

    /// 保留式思考开不开(未设置时是关)
    static var preservesThinking: Bool {
        UserDefaults.standard.object(forKey: preserveThinkingKey) == nil ? false : UserDefaults.standard.bool(forKey: preserveThinkingKey)
    }

    /// 思考回传开不开(未设置时是开)
    static var carriesReasoning: Bool {
        UserDefaults.standard.object(forKey: carryReasoningKey) == nil ? defaultCarryReasoning : UserDefaults.standard.bool(forKey: carryReasoningKey)
    }
}
