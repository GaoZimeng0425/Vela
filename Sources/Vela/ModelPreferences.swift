import Foundation

/// 模型运行时配置(工单 10):UserDefaults 键 + 内置默认,设置页写、组装层读。
/// 改动重启 Vela 生效(模型实例随 AppEnvironment 常驻)。
enum ModelPreferences {

    static let brainKey = "vela.model.brain"
    static let effortKey = "vela.model.reasoningEffort"
    static let multimodalKey = "vela.model.multimodal"
    static let visionKey = "vela.model.vision"

    /// 默认按工单 10 基准选定(2026-10-21 两轮 45 次/模型:flashx 22/30 正确且最快 ~4.5s;
    /// 5.3 20/30 ~4.8s;turbo 24/30 最准但最慢 ~5.2s)。设置页可改。
    static let defaultBrain = "glm-5.3-flashx"
    /// glm-5.x 不能关思考,只能调强度(实测 HTTP 400);low = 单步 GUI 决策够用
    static let defaultEffort = "low"
    static let defaultVision = "glm-5.3-flash"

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

    /// 视觉模型名(多模态开时用;空串回落默认)。
    static var visionModel: String {
        let value = UserDefaults.standard.string(forKey: visionKey) ?? defaultVision
        return value.isEmpty ? defaultVision : value
    }
}
