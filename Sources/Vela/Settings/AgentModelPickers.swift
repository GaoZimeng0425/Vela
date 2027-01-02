import SwiftUI

/// agent 编辑弹窗里的模型与思考强度两项(ADR-0047)。空串 = 沿用全局
struct AgentModelPickers: View {
    let config: ModelConfig
    @Binding var model: String
    @Binding var effort: String

    /// 文件里写的不在清单里(模型删了、只写了模型名):照样列出来,保存不丢
    private var references: [String] {
        let listed = config.references
        return model.isEmpty || listed.contains(model) ? listed : listed + [model]
    }

    var body: some View {
        Hinted(hint: "这个 agent 用哪个决策模型;认不出的写法退回全局那个。") {
            Picker("模型", selection: $model) {
                Text("沿用全局").tag("")
                ForEach(references, id: \.self) { Text($0).tag($0) }
            }
        }
        // 不支持思考的模型上强度没用:只有已经写了值时才留着给用户改掉
        if config.supportsEffort(model.isEmpty ? nil : model) || !effort.isEmpty {
            Picker("思考强度", selection: $effort) {
                Text("沿用全局").tag("")
                ForEach(ModelPreferences.effortLevels, id: \.self) { Text(ComposerCommands.effortLabel($0)).tag($0) }
            }
        }
    }
}
