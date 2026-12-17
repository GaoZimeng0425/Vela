import SwiftUI
import StatusSurface

/// 模型页(工单 10):决策模型 / 思考强度 / 多模态开关 / 视觉模型。
/// 模型实例随 AppEnvironment 常驻:思考强度即时生效,其余改动重启生效(页脚注明)。
struct ModelSettingsPage: View {
    @AppStorage(ModelPreferences.brainKey) private var brain = ModelPreferences.defaultBrain
    @AppStorage(ModelPreferences.effortKey) private var effort = ModelPreferences.defaultEffort
    @AppStorage(ModelPreferences.multimodalKey) private var multimodal = true
    @AppStorage(ModelPreferences.visionKey) private var vision = ModelPreferences.defaultVision

    var body: some View {
        Form {
            Section {
                TextField("决策模型", text: $brain)
                Picker("思考强度", selection: $effort) {
                    Text("低(low)").tag("low")
                    Text("高(high)").tag("high")
                    Text("最大(max)").tag("max")
                }
            } header: {
                Text("决策(文本轮)")
            } footer: {
                Text("听到指令后做决策的模型,如 glm-5.3、glm-5.3-flashx、glm-5-turbo;思考强度影响速度与深谋。")
            }

            Section {
                Toggle("启用多模态(视觉)", isOn: $multimodal)
                if multimodal {
                    TextField("视觉模型", text: $vision)
                }
            } header: {
                Text("视觉")
            } footer: {
                Text(multimodal
                     ? "look 工具看截图用的多模态模型,如 glm-5.3-flash。"
                     : "已关闭:look 工具从目录摘除,大脑纯文本决策(靠屏幕观察的文字版)。")
            }

            Section {
                Text("思考强度即时生效;其余改动重启 Vela 后生效(模型实例随启动装配)。")
                    .font(DesignTokens.Typography.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}
