import SwiftUI
import Provider
import StatusSurface

/// 模型页(工单 10):决策模型与它的接口地址、key、能不能看图 / 思考强度 / 思考回传 / 多模态开关与视觉模型,外加上下文窗口与单次输出上限
/// (ADR-0026 第 3、5 节)。模型实例与压缩器随 AppEnvironment 常驻:思考强度与思考回传即时生效,其余改动重启生效(页脚注明)。
struct ModelSettingsPage: View {
    @AppStorage(ModelPreferences.brainKey) private var brain = ModelPreferences.defaultBrain
    @AppStorage(ModelPreferences.effortKey) private var effort = ModelPreferences.defaultEffort
    @AppStorage(ModelPreferences.carryReasoningKey) private var carryReasoning = ModelPreferences.defaultCarryReasoning
    @AppStorage(ModelPreferences.multimodalKey) private var multimodal = true
    /// 空串 = 没填过(实际用哪个见 `ModelPreferences.effectiveVisionModel`)
    @AppStorage(ModelPreferences.visionKey) private var vision = ""
    @AppStorage(ModelPreferences.contextWindowKey) private var contextWindow = ModelPreferences.defaultContextWindow
    @AppStorage(ModelPreferences.maxOutputTokensKey) private var maxOutputTokens = ModelPreferences.defaultMaxOutputTokens
    /// 没设置过是 nil,按模型名与多模态开关推默认值(见 `ModelPreferences.defaultBrainSeesImages`)
    @AppStorage(ModelPreferences.brainSeesImagesKey) private var seesImagesChoice: Bool?

    @State private var brainAddress: ModelAddressFieldModel
    @State private var visionAddress: ModelAddressFieldModel
    @State private var brainKeyField: ModelKeyFieldModel
    @State private var visionKeyField: ModelKeyFieldModel

    /// `resolver` 可注入:离屏出图与预览用内存替身,不碰真钥匙串
    init(resolver: ModelKeyResolver = .live(), defaults: UserDefaults = .standard) {
        func address(_ key: String, _ emptyMeaning: String) -> ModelAddressFieldModel {
            ModelAddressFieldModel(stored: defaults.string(forKey: key) ?? "", emptyMeaning: emptyMeaning) {
                defaults.set($0, forKey: key)
            }
        }
        _brainAddress = State(initialValue: address(ModelPreferences.endpointKey, "默认的智谱地址"))
        _visionAddress = State(initialValue: address(ModelPreferences.visionEndpointKey, "与决策模型相同"))
        _brainKeyField = State(initialValue: ModelKeyFieldModel(resolver: resolver))
        _visionKeyField = State(initialValue: ModelKeyFieldModel(resolver: resolver))
    }

    private var seesImages: Bool {
        seesImagesChoice ?? ModelPreferences.defaultBrainSeesImages(
            multimodal: multimodal, brain: brain.isEmpty ? ModelPreferences.defaultBrain : brain,
            vision: effectiveVision)
    }

    private var effectiveVision: String? {
        ModelPreferences.effectiveVisionModel(stored: vision, visionEndpointText: visionAddress.stored,
                                              brainEndpoint: brainEndpoint)
    }

    private var visionModelHint: String {
        visionEndpoint?.isGLM == false
            ? "填这个地址上能看图的模型名;不填 = 不看图"
            : "不填用 \(ModelPreferences.defaultVision)"
    }

    private var brainEndpoint: ModelEndpoint? { brainAddress.endpoint(whenEmpty: .default) }
    private var visionEndpoint: ModelEndpoint? { visionAddress.endpoint(whenEmpty: brainEndpoint) }

    /// 在视觉块里动过东西就把「能看图」定下来:免得模型名改到与决策模型相同时,这一块自己收起来
    private func pinned<Value: Equatable>(_ binding: Binding<Value>) -> Binding<Value> {
        Binding(get: { binding.wrappedValue }, set: {
            // 值没变不算动过:输入框随视觉块消失时可能原样回写一次
            guard $0 != binding.wrappedValue else { return }
            seesImagesChoice = false
            binding.wrappedValue = $0
        })
    }

    var body: some View {
        Form {
            Section {
                TextField("决策模型", text: $brain)
                ModelAddressRow(title: "接口地址", hint: "OpenAI 兼容接口的基址或完整地址;留空用智谱",
                                placeholder: ModelEndpoint.defaultText, model: brainAddress)
                ModelKeyRow(title: "API key", addressPending: brainAddress.isPending, model: brainKeyField)
                Toggle("能看图", isOn: Binding(get: { seesImages }, set: { seesImagesChoice = $0 }))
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
                     + (brainEndpoint?.isGLM == false
                        ? "这个地址不是智谱:思考强度不发;对方返回过的思考在「思考回传」开着时仍会带回,接口不认就关掉它;"
                          + "单次输出上限要不超过那个模型的上限。"
                        : "")
                     + (seesImages ? "能看图:look、read_image 和带截图的请求都用它。" : "")
                     + (carryReasoning
                        ? "思考回传:每次请求把模型之前想过的内容原样带回,让它接着上一步想;多带的思考占不到输入的 1%。"
                        : "思考回传已关:每次请求不带之前想过的内容。"))
            }

            if !seesImages {
                visionSection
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
                Text("思考强度与思考回传即时生效;接口地址、key 等其余改动重启 Vela 后生效(模型实例随启动装配)。")
                    .font(DesignTokens.Typography.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .onAppear { showKeyTargets() }
        .onChange(of: brainEndpoint) { showKeyTargets() }
        .onChange(of: visionEndpoint) { showKeyTargets() }
        // 在视觉块里填了地址,同样把「能看图」定下来(见 `pinned`)。用户自己选过的不动:
        // 打开「能看图」时视觉块消失、地址框才提交,这时再改回去开关就弹回来了
        .onChange(of: visionAddress.stored) { if seesImagesChoice == nil { seesImagesChoice = false } }
    }

    private func showKeyTargets() {
        brainKeyField.show(brainEndpoint)
        visionKeyField.show(visionEndpoint)
    }

    private var visionSection: some View {
        Section {
            Toggle("启用多模态(视觉)", isOn: pinned($multimodal))
            if multimodal {
                Hinted(hint: visionModelHint) {
                    TextField("视觉模型", text: pinned($vision),
                              prompt: Text(effectiveVision == nil ? "不填 = 不看图" : ModelPreferences.defaultVision))
                }
                ModelAddressRow(title: "视觉接口地址", hint: "留空 = 与决策模型相同",
                                placeholder: "与决策模型相同", model: visionAddress)
                if let visionEndpoint, visionEndpoint.origin == brainEndpoint?.origin {
                    Text("与决策模型同一来源,共用上面的 key。")
                        .font(DesignTokens.Typography.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ModelKeyRow(title: "视觉 API key", addressPending: visionAddress.isPending, model: visionKeyField)
                }
            }
        } header: {
            Text("视觉")
        } footer: {
            Text(multimodal
                 ? (effectiveVision == nil ? "还没有视觉模型:look 工具不装,指点截的图也不发。" : "look 工具看截图用的多模态模型。")
                 : "已关闭:look 工具从目录摘除,大脑纯文本决策(靠屏幕观察的文字版),指点截的图也不发。")
        }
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
