import Plugins
import StatusSurface
import SwiftUI

/// 一个参数:按类型用对的控件。敏感的只用密码格,已经存着的不读回来
struct PluginParameterField: View {
    let parameter: PluginParameter
    let isStored: Bool
    @Binding var draft: PluginDraft

    private var key: String { parameter.key }
    private var title: String { AuthoredText.oneLine(parameter.title) }
    private var label: String { parameter.required ? "\(title)(必填)" : title }

    /// 空格子里的灰字:让人看得出能填。敏感的默认值不往外写
    var prompt: String {
        if !parameter.sensitive, let value = parameter.defaultValue?.text, !value.isEmpty { return value }
        return parameter.required ? "必填" : "可不填"
    }

    /// 存着的点了「更改」:空着交上去就是不改
    var secretPrompt: String { isStored && draft.replacing.contains(key) ? "留空就不改" : prompt }

    /// 作者的说明,接上范围、默认值、多值写法
    var hint: String {
        var parts = [AuthoredText.oneLine(parameter.summary)]
        let low = parameter.minimum.map { PluginValue.number($0).text }
        let high = parameter.maximum.map { PluginValue.number($0).text }
        if let low, let high {
            parts.append("\(low) 到 \(high)")
        } else if let low {
            parts.append("不小于 \(low)")
        } else if let high {
            parts.append("不大于 \(high)")
        }
        if parameter.multiple, parameter.options == nil {
            parts.append(parameter.sensitive ? "多个值用英文逗号隔开" : "一行一个")
        }
        if let value = parameter.defaultValue?.text, !value.isEmpty, !parameter.sensitive, parameter.type != .boolean {
            parts.append("不填就用 \(value)")
        }
        return parts.filter { !$0.isEmpty }.joined(separator: "。")
    }

    var body: some View {
        if parameter.sensitive {
            Hinted(hint: hint) { secret }
        } else if parameter.type == .boolean {
            Hinted(hint: hint) { Toggle(label, isOn: flag) }
        } else if let options = parameter.options {
            Hinted(hint: hint) { choices(options) }
        } else if parameter.multiple {
            LongField(name: label, text: text, lines: 2...6, hint: hint, prompt: prompt)
        } else if parameter.type == .directory || parameter.type == .file {
            Hinted(hint: hint) { path }
        } else {
            Hinted(hint: hint) { TextField(label, text: text, prompt: Text(prompt)) }
        }
    }

    @ViewBuilder private var secret: some View {
        if draft.cleared.contains(key) {
            LabeledContent(label) {
                Text("保存后清空")
                Button("撤销") { draft.cleared.remove(key) }
                    .accessibilityLabel("撤销清空「\(title)」")
            }
        } else if isStored, !draft.replacing.contains(key) {
            LabeledContent(label) {
                Text("已存在钥匙串")
                Button("更改") { draft.replacing.insert(key) }
                    .accessibilityLabel("更改「\(title)」")
                Button("清空") { draft.cleared.insert(key) }
                    .accessibilityLabel("清空「\(title)」")
            }
        } else {
            HStack(spacing: DesignTokens.Spacing.sm) {
                SecureField(label, text: Binding(get: { draft.secrets[key] ?? "" }, set: { draft.secrets[key] = $0 }),
                            prompt: Text(secretPrompt))
                if isStored {
                    Button("不改了") { draft.keepStored(key) }
                        .accessibilityLabel("不改「\(title)」了")
                }
            }
        }
    }

    @ViewBuilder private func choices(_ options: [String]) -> some View {
        if parameter.multiple {
            LabeledContent(label) {
                VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                    ForEach(options, id: \.self) { option in
                        Toggle(option, isOn: picked(option)).toggleStyle(.checkbox)
                    }
                }
            }
        } else {
            Picker(label, selection: text) {
                if (draft.texts[key] ?? "").isEmpty { Text("没选").tag("") }
                ForEach(options, id: \.self) { Text($0).tag($0) }
            }
        }
    }

    private var path: some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            TextField(label, text: text, prompt: Text(prompt))
            Button("选择…") {
                if let picked = PluginPaths.pick(directory: parameter.type == .directory) { draft.texts[key] = picked }
            }
            .accessibilityLabel("为「\(title)」选择\(parameter.type == .directory ? "文件夹" : "文件")")
        }
    }

    private var text: Binding<String> {
        Binding(get: { draft.texts[key] ?? "" }, set: { draft.texts[key] = $0 })
    }

    private var flag: Binding<Bool> {
        Binding(get: { draft.flags[key] ?? false }, set: { draft.flags[key] = $0 })
    }

    private func picked(_ option: String) -> Binding<Bool> {
        Binding(get: { draft.chosen[key]?.contains(option) == true },
                set: { if $0 { draft.chosen[key, default: []].insert(option) } else { draft.chosen[key]?.remove(option) } })
    }
}
