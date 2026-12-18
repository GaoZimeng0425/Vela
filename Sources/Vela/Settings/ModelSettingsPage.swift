import SwiftUI
import StatusSurface

/// 模型页(工单 10):决策模型 / 思考强度 / 思考回传 / 多模态开关 / 视觉模型,外加上下文窗口与单次输出上限
/// (ADR-0026 第 3、5 节)。模型实例与压缩器随 AppEnvironment 常驻:思考强度与思考回传即时生效,其余改动重启生效(页脚注明)。
struct ModelSettingsPage: View {
    @AppStorage(ModelPreferences.brainKey) private var brain = ModelPreferences.defaultBrain
    @AppStorage(ModelPreferences.effortKey) private var effort = ModelPreferences.defaultEffort
    @AppStorage(ModelPreferences.carryReasoningKey) private var carryReasoning = ModelPreferences.defaultCarryReasoning
    @AppStorage(ModelPreferences.multimodalKey) private var multimodal = true
    @AppStorage(ModelPreferences.visionKey) private var vision = ModelPreferences.defaultVision
    @AppStorage(ModelPreferences.contextWindowKey) private var contextWindow = ModelPreferences.defaultContextWindow
    @AppStorage(ModelPreferences.maxOutputTokensKey) private var maxOutputTokens = ModelPreferences.defaultMaxOutputTokens

    var body: some View {
        Form {
            Section {
                TextField("决策模型", text: $brain)
                Picker("思考强度", selection: $effort) {
                    Text("低(low)").tag("low")
                    Text("高(high)").tag("high")
                    Text("最大(max)").tag("max")
                }
                Toggle("思考回传", isOn: $carryReasoning)
            } header: {
                Text("决策(文本轮)")
            } footer: {
                Text("听到指令后做决策的模型,如 glm-5.3、glm-5.3-flashx、glm-5-turbo;思考强度影响速度与深谋。"
                     + (carryReasoning
                        ? "思考回传:每次请求把模型之前想过的内容原样带回,让它接着上一步想;多花约 1.5% 的输入 token。"
                        : "思考回传已关:每次请求不带之前想过的内容。"))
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
                NumberField(
                    title: "上下文窗口", value: $contextWindow, range: ModelPreferences.contextWindowRange,
                    hint: "token;用量达到它的 80% 触发压缩")
                NumberField(
                    title: "单次输出上限", value: $maxOutputTokens, range: ModelPreferences.maxOutputTokensRange,
                    hint: "token;随每次请求发给模型接口(max_tokens)")
            } header: {
                Text("窗口与输出")
            } footer: {
                // 生效时机按代码核对过(2026-12-17):两项都在启动装配时读一次;
                // 干活 Agent 的压缩器随 /reload 重建时也会按新窗口重读,单次输出上限只有重启才重读
                Text("两项都是启动装配时读的,重启 Vela 后生效;干活 Agent 在运行中 /reload 时也会按新窗口重建。"
                     + "glm-5.3 系列最大输出 128K,再大接口会拒。")
            }

            Section {
                Text("思考强度与思考回传即时生效;其余改动重启 Vela 后生效(模型实例随启动装配)。")
                    .font(DesignTokens.Typography.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    /// 解析一项数字输入:范围内的整数才算数;空白、带别的字符、超范围都返回 nil(调用方不落盘,提示用)
    static func parse(_ text: String, in range: ClosedRange<Int>) -> Int? {
        guard let number = Int(text.trimmingCharacters(in: .whitespaces)), range.contains(number) else { return nil }
        return number
    }
}

/// 一项数字设置:输入解析成范围内的整数才落盘;非法输入不落盘,行下提示一句(ADR-0026 第 3 节)。
/// 范围的提示常驻在标题下,解析失败再点红一句
private struct NumberField: View {
    let title: String
    @Binding var value: Int
    let range: ClosedRange<Int>
    let hint: String

    @State private var text = ""
    @State private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
            LabeledContent {
                TextField(title, text: $text)
                    .multilineTextAlignment(.trailing)
                    .frame(maxWidth: 160)
            } label: {
                VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                    Text(title)
                    Text(hint).font(DesignTokens.Typography.caption).foregroundStyle(.secondary)
                }
            }
            .onAppear { text = String(value) }
            .onChange(of: text) { _, newValue in
                if let parsed = ModelSettingsPage.parse(newValue, in: range) {
                    value = parsed
                    problem = nil
                } else {
                    problem = "没写进去:要 \(range.lowerBound) – \(range.upperBound) 之间的整数"
                }
            }
            if let problem {
                Text(problem).font(DesignTokens.Typography.caption).foregroundStyle(DesignTokens.Colors.red)
            }
        }
    }
}
