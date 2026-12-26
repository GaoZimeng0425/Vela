import AgentCore
import Foundation
import Plugins

/// 插件弹窗里填到一半的那一份。纯值:问题清单与交上去的内容都从它算
struct PluginDraft: Equatable {
    /// 不敏感的文字、数字、路径;多值的一行一个
    var texts: [String: String] = [:]
    var flags: [String: Bool] = [:]
    /// 给了选项又能多选的
    var chosen: [String: Set<String>] = [:]
    /// 敏感参数这次新填的。已经存着的真值不读回来
    var secrets: [String: String] = [:]
    /// 点了「更改」、露出密码格的
    var replacing: Set<String> = []
    var cleared: Set<String> = []
    var reportInstruction = ""
    var agents: Set<String> = []
    /// 动作名 → 权限选单上现在选的
    var permissions: [String: ActionPermission] = [:]

    /// `defaultAgent`:头一次打开时预先勾上的(主 Agent)
    init(_ plugin: PluginInfo, defaultAgent: String) {
        for parameter in plugin.parameters where !parameter.sensitive {
            let value = plugin.values[parameter.key]
            if parameter.type == .boolean {
                flags[parameter.key] = (value ?? parameter.defaultValue)?.text == "true"
            } else if parameter.multiple, parameter.options != nil {
                chosen[parameter.key] = Set(Self.items(value))
            } else if let value {
                texts[parameter.key] = parameter.multiple ? Self.items(value).joined(separator: "\n") : value.text
            }
        }
        reportInstruction = plugin.reportInstruction ?? ""
        permissions = Dictionary(plugin.actions.map { ($0.name, $0.permission) }) { first, _ in first }
        agents = Set(plugin.agents)
        if plugin.review == .firstOpen, agents.isEmpty { agents = [defaultAgent] }
    }

    private static func items(_ value: PluginValue?) -> [String] {
        switch value {
        case .list(let items): items
        case nil: []
        case .some(let other): other.text.split(separator: ",").map(String.init)
        }
    }

    /// 这个参数现在填的值;没填是 nil
    func value(of parameter: PluginParameter) -> PluginValue? {
        if parameter.sensitive {
            return typed(secrets[parameter.key], parameter, separator: ",")
        }
        if parameter.type == .boolean { return .bool(flags[parameter.key] ?? false) }
        if parameter.multiple, let options = parameter.options {
            let picked = options.filter { chosen[parameter.key]?.contains($0) == true }
            return picked.isEmpty ? nil : .list(picked)
        }
        return typed(texts[parameter.key], parameter, separator: "\n")
    }

    private func typed(_ text: String?, _ parameter: PluginParameter, separator: Character) -> PluginValue? {
        guard let text else { return nil }
        if parameter.multiple {
            let items = text.split(separator: separator)
                .map { Self.expanded($0.trimmingCharacters(in: .whitespaces), parameter) }.filter { !$0.isEmpty }
            return items.isEmpty ? nil : .list(items)
        }
        // 密钥原样交,一个空格也可能是它的一部分;别的去掉两边的空白
        var kept = parameter.sensitive ? text : text.trimmingCharacters(in: .whitespacesAndNewlines)
        kept = Self.expanded(kept, parameter)
        guard !kept.isEmpty else { return nil }
        if parameter.type == .number, let number = Double(kept), number.isFinite { return .number(number) }
        return .string(kept)
    }

    /// 后台不认 ~:界面上照展开的查过放行了,交上去的也得是展开的
    private static func expanded(_ text: String, _ parameter: PluginParameter) -> String {
        guard parameter.type == .directory || parameter.type == .file else { return text }
        return (text as NSString).expandingTildeInPath
    }

    /// 点了「更改」又不想改了:退回「已存在钥匙串」
    mutating func keepStored(_ key: String) {
        replacing.remove(key)
        secrets[key] = nil
    }

    /// 一项一句:「标题:问题」
    func problems(_ parameters: [PluginParameter], stored: Set<String>,
                  kind: (String) -> PluginFileKind?) -> [String] {
        parameters.compactMap { parameter in
            let value = value(of: parameter)
            let keepsStored = parameter.sensitive && value == nil
                && stored.contains(parameter.key) && !cleared.contains(parameter.key)
            guard !keepsStored else { return nil }
            return parameter.problem(with: value, kind: kind).map { "\(parameter.title):\($0)" }
        }
    }

    /// `since`:弹窗开着时自己存进去过一次的,权限按那一份比
    func edit(for plugin: PluginInfo, approving: Bool, since saved: PluginInfo? = nil) -> PluginEdit {
        var values: [String: PluginValue] = [:]
        var fresh: [String: String] = [:]
        for parameter in plugin.parameters {
            guard let value = value(of: parameter) else { continue }
            if parameter.sensitive {
                fresh[parameter.key] = value.text
            } else if parameter.type != .boolean || plugin.values[parameter.key] != nil
                || value.text != (parameter.defaultValue?.text ?? "false") {
                // 没动过的开关不写进去:作者以后改默认值,它跟着走
                values[parameter.key] = value
            }
        }
        let instruction = reportInstruction.trimmingCharacters(in: .whitespacesAndNewlines)
        var result = PluginEdit(values: values, secrets: fresh, cleared: cleared.subtracting(fresh.keys),
                                reportInstruction: instruction.isEmpty ? nil : instruction,
                                agents: agents.sorted(), approves: approving ? plugin.fingerprint : nil)
        result.permissions = changedPermissions(from: saved ?? plugin)
        if !result.permissions.isEmpty { result.definition = (saved ?? plugin).definition }
        return result
    }

    /// 只交改过的:弹窗开着时别处(审批卡、「始终允许」页)改了的不被盖回去
    private func changedPermissions(from plugin: PluginInfo) -> [String: ActionPermission] {
        let shown = Dictionary(plugin.actions.map { ($0.name, $0.permission) }) { first, _ in first }
        return permissions.filter { shown[$0.key] != $0.value }
    }
}
