import Foundation
import Provider

/// 模型运行时配置(工单 10):UserDefaults 键 + 内置默认,设置页写、组装层读。
/// 思考强度与思考回传每次请求现读,改了即时生效;其余改动重启 Vela 生效(模型实例随 AppEnvironment 常驻)。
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
    /// 决策模型的上下文窗口(token);模型页可改(ADR-0026 第 3 节)。
    /// 只在启动时读一次(压缩器随 AppEnvironment 常驻;干活 Agent 随 /reload 重建时也会重读):改了要重启 Vela 才生效
    static let contextWindowKey = "vela.model.contextWindow"
    /// 单次输出上限(token,请求里的 `max_tokens`;ADR-0026 4.2):原先写死 2048。模型页可改
    static let maxOutputTokensKey = "vela.model.maxOutputTokens"
    /// 保留式思考(ADR-0026 第 5 节):开了模型请求里带 `thinking.clear_thinking: false`。默认不开;设置页没有这一项——
    /// 思考回传开着时它会跟着开,要单独开时 `defaults write vela.model.preserveThinking -bool true`
    static let preserveThinkingKey = "vela.model.preserveThinking"
    /// 思考回传(ADR-0026 第 5 节):开了每次请求把模型之前想过的内容原样带回。模型页可改;每次请求现读,切了立即生效
    static let carryReasoningKey = "vela.model.carryReasoning"

    /// 用户拍板(2026-10-21):决策模型默认 glm-5.3-flash;设置页可改。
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
    /// 单次输出上限默认 32768(ADR-0026 4.2):智谱 glm-5.3 系列最大输出 128K(思考的 token 算不算在里面还没核实,ADR-0026 第 2 节);再大就在模型页改
    static let defaultMaxOutputTokens = 32_768
    /// 模型页两项控件的范围(ADR-0026 第 3 节,批次二·乙实施定):窗口下限给最小的可用窗口(8 千),
    /// 上限给到 400 万(比现役模型的最大窗口高一个量级);单次输出 256 起、到 131072(模型页写着最大输出 128K)。
    /// 范围外不落盘:离谱的数会原样发 `max_tokens`,由端点拒掉(批次一实施记录)
    static let contextWindowRange = 8_000...4_000_000
    static let maxOutputTokensRange = 256...131_072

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

    static var endpointText: String { UserDefaults.standard.string(forKey: endpointKey) ?? "" }

    static var visionEndpointText: String { UserDefaults.standard.string(forKey: visionEndpointKey) ?? "" }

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

    static var brainSeesImages: Bool {
        if let chosen = UserDefaults.standard.object(forKey: brainSeesImagesKey) as? Bool { return chosen }
        let brainEndpoint = try? ModelEndpoint.parse(endpointText.orDefaultEndpoint).get()
        let vision = effectiveVisionModel(stored: storedVisionModel, visionEndpointText: visionEndpointText,
                                          brainEndpoint: brainEndpoint)
        return defaultBrainSeesImages(multimodal: multimodal, brain: brainModel, vision: vision)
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

    /// 思考回传开不开(未设置时是开)
    static var carriesReasoning: Bool {
        UserDefaults.standard.object(forKey: carryReasoningKey) == nil ? defaultCarryReasoning : UserDefaults.standard.bool(forKey: carryReasoningKey)
    }

    /// 用户填的视觉模型名(没填过是空串;实际用哪个见 `effectiveVisionModel`)
    static var storedVisionModel: String { UserDefaults.standard.string(forKey: visionKey) ?? "" }
}
