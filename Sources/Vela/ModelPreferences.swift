import Foundation

/// 模型运行时配置(工单 10):UserDefaults 键 + 内置默认,设置页写、组装层读。
/// 改动重启 Vela 生效(模型实例随 AppEnvironment 常驻)。
enum ModelPreferences {

    static let brainKey = "vela.model.brain"
    static let effortKey = "vela.model.reasoningEffort"
    static let multimodalKey = "vela.model.multimodal"
    static let visionKey = "vela.model.vision"
    /// 决策模型的上下文窗口(token);设置页暂不露出,需要时 `defaults write` 覆盖这个键。
    /// 只在启动时读一次(压缩器随 AppEnvironment 常驻):换决策模型或 defaults write 之后要重启 Vela 才生效
    static let contextWindowKey = "vela.model.contextWindow"

    /// 用户拍板(2026-10-21):决策模型默认 glm-5.3-flash;设置页可改。
    static let defaultBrain = "glm-5.3-flash"
    /// glm-5.x 不能关思考,只能调强度(实测 HTTP 400);low = 单步 GUI 决策够用
    static let defaultEffort = "low"
    static let defaultVision = "glm-5.3-flash"
    /// 上下文窗口默认 128000:保守值(没核实 glm-5.3 系列的确切窗口,宁小勿大——偏小只会早一点瘦身,
    /// 偏大则可能先撞接口的「上下文超长」)。记账按它的 80% 触发压缩(ADR-0024 4.8 第 3 条)
    static let defaultContextWindow = 128_000

    /// 决策模型名(空串回落默认)。
    static var brainModel: String {
        let value = UserDefaults.standard.string(forKey: brainKey) ?? defaultBrain
        return value.isEmpty ? defaultBrain : value
    }

    /// 思考强度 low | high | max(非法值回落 low)。
    static var reasoningEffort: String {
        let value = UserDefaults.standard.string(forKey: effortKey) ?? defaultEffort
        return ["low", "high", "max"].contains(value) ? value : defaultEffort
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

    /// 视觉模型名(多模态开时用;空串回落默认)。
    static var visionModel: String {
        let value = UserDefaults.standard.string(forKey: visionKey) ?? defaultVision
        return value.isEmpty ? defaultVision : value
    }
}
