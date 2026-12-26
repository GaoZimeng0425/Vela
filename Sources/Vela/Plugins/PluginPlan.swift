import Foundation
import Plugins

/// 一个装着的插件这次该怎么办(纯函数)。第一批只起本机文件夹插件的 `services`
struct PluginPlan: Equatable {
    enum Verdict: Equatable {
        case off
        /// 起不了,原因给用户看
        case blocked(String)
        case needsConfig([String])
        /// 代入了真值的进程定义
        case ready([PluginProcessSpec])
    }

    let verdict: Verdict
    /// 起得来、但有一部分这一版做不到
    var notes: [String] = []
    /// 要交给遮密钥那一层盯着的值
    var secrets: [String] = []

    static func make(_ plugin: InstalledPlugin, system: [String: String]) -> PluginPlan {
        if let problem = plugin.problem { return PluginPlan(verdict: .blocked(problem)) }
        guard let record = plugin.record, let manifest = plugin.manifest else {
            return PluginPlan(verdict: .blocked("清单读不出"))
        }
        guard record.enabled else { return PluginPlan(verdict: .off) }
        if record.values.values.contains(where: { $0.text == "${keychain}" }) {
            return PluginPlan(verdict: .blocked("这一版还不会从钥匙串取插件的参数,先把值直接写在 state.json 里"))
        }
        guard !manifest.services.isEmpty else {
            return PluginPlan(verdict: .blocked("只有 mcpServers 或 skill,这一版还不接"))
        }
        let resolver = PluginResolver(parameters: manifest.parameters, values: record.values,
                                      root: plugin.codeDirectory, data: plugin.dataDirectory, system: system)
        if !resolver.missing.isEmpty { return PluginPlan(verdict: .needsConfig(resolver.missing)) }
        for parameter in manifest.parameters {
            guard let value = record.values[parameter.key], !value.text.isEmpty else { continue }
            if let problem = parameter.problem(with: value, kind: fileKind) {
                return PluginPlan(verdict: .blocked("参数 \(parameter.key):\(problem)"))
            }
        }
        let secrets = manifest.parameters.filter(\.sensitive).compactMap { record.values[$0.key]?.text }
        return PluginPlan(verdict: .ready(manifest.services.map(resolver.resolve)), notes: notes(manifest), secrets: secrets)
    }

    private static func notes(_ manifest: PluginManifest) -> [String] {
        let withheld = manifest.services.flatMap(\.actions).compactMap { action -> String? in
            switch action.suggested {
            case .ask: "\(action.name) 要每次都问,这一版还做不到,先不给 agent 用"
            case .deny: "\(action.name) 作者建议不允许,先不给 agent 用"
            case .follow, .allow, nil: nil
            }
        }
        let later = manifest.servers.isEmpty && manifest.skills.isEmpty ? [] : ["mcpServers 和 skill 这一版还不接"]
        return withheld + later + manifest.notices
    }

    private static func fileKind(_ path: String) -> PluginFileKind? {
        var directory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &directory) else { return nil }
        return directory.boolValue ? .directory : .file
    }

    /// `/reload` 摘要里这个插件的那一行。`state`:在跑的现在什么样
    func line(_ name: String, state: PluginState?) -> String {
        let status = switch verdict {
        case .off: "没开"
        case .blocked(let reason): "没启动:\(reason)"
        case .needsConfig(let missing): "缺参数 \(missing.joined(separator: "、"))"
        case .ready: Self.describe(state)
        }
        return "\(name) \(status)" + (notes.isEmpty ? "" : "(\(notes.joined(separator: ";")))")
    }

    private static func describe(_ state: PluginState?) -> String {
        switch state {
        case .connected: "已接入"
        case .launched: "已拉起,还没接入"
        case .failed(let failure): failure.retryAt == nil ? "停下了:\(failure.reason)" : "出错,会重试:\(failure.reason)"
        case .needsConfig(let missing): "缺参数 \(missing.joined(separator: "、"))"
        case .off, nil: "没开"
        }
    }
}
