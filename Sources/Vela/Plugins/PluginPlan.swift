import Foundation
import Plugins

/// 一个装着的插件这次该怎么办(纯函数)。第一批只起本机文件夹插件的 `services`
struct PluginPlan: Equatable {
    /// 没有常驻服务的插件打开了也不会有动静
    static let nothingToRun = "它带的是工具或技能,这一版还接不了"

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

    static func make(_ plugin: InstalledPlugin, system: [String: String], keychain: PluginKeychain = .init()) -> PluginPlan {
        if let problem = plugin.problem { return PluginPlan(verdict: .blocked(problem)) }
        guard let record = plugin.record, let manifest = plugin.manifest else {
            return PluginPlan(verdict: .blocked("清单读不出"))
        }
        guard record.enabled else { return PluginPlan(verdict: .off) }
        // 认可过的命令变了就不启动;没认可过、手写开着的照跑
        if let approved = record.approved, approved != manifest.fingerprint {
            return PluginPlan(verdict: .blocked("要跑的命令变了,打开看一眼"))
        }
        if let failure = keychain.failure { return PluginPlan(verdict: .blocked(failure)) }
        guard !manifest.services.isEmpty else { return PluginPlan(verdict: .blocked(nothingToRun)) }
        let values = keychain.filling(record.values)
        let resolver = PluginResolver(parameters: manifest.parameters, values: values,
                                      root: plugin.codeDirectory, data: plugin.dataDirectory, system: system)
        let missing = missing(manifest, record: record, resolver: resolver, filled: values)
        if !missing.isEmpty { return PluginPlan(verdict: .needsConfig(missing)) }
        for parameter in manifest.parameters {
            guard let value = values[parameter.key], !value.text.isEmpty else { continue }
            if let problem = parameter.problem(with: value, kind: fileKind) {
                return PluginPlan(verdict: .blocked("参数 \(parameter.key):\(problem)"))
            }
        }
        let secrets = manifest.parameters.filter { $0.sensitive || keychain.values[$0.key] != nil }
            .flatMap { PluginRedaction.pieces(of: values[$0.key]?.text ?? "") }
        return PluginPlan(verdict: .ready(manifest.services.map(resolver.resolve)), notes: notes(manifest), secrets: secrets)
    }

    /// 关着的也要知道缺什么(开关点不开)
    static func missing(_ plugin: InstalledPlugin, keychain: PluginKeychain) -> [String] {
        guard let record = plugin.record, let manifest = plugin.manifest else { return [] }
        let values = keychain.filling(record.values)
        let resolver = PluginResolver(parameters: manifest.parameters, values: values,
                                      root: plugin.codeDirectory, data: plugin.dataDirectory, system: [:])
        return missing(manifest, record: record, resolver: resolver, filled: values)
    }

    /// 必填没填的,加上存过钥匙串、现在里面没有的(选填的也算:用户填过,不能悄悄按没填跑)
    private static func missing(_ manifest: PluginManifest, record: PluginRecord, resolver: PluginResolver,
                                filled: [String: PluginValue]) -> [String] {
        manifest.parameters.map(\.key).filter { key in
            resolver.missing.contains(key) || (record.values[key] != nil && filled[key] == nil)
        }
    }

    /// `/reload` 摘要用的说明:先不给 agent 的动作,加上下面那几条
    static func notes(_ manifest: PluginManifest) -> [String] {
        let withheld = manifest.services.flatMap(\.actions).compactMap { action -> String? in
            switch action.suggested {
            case .ask: "\(action.name) 要每次都问,这一版还做不到,先不给 agent 用"
            case .deny: "\(action.name) 作者建议不允许,先不给 agent 用"
            case .follow, .allow, nil: nil
            }
        }
        return withheld + partial(manifest)
    }

    /// 这一版做不到的部分。动作的不在里面:设置页的动作行自己写着
    static func partial(_ manifest: PluginManifest) -> [String] {
        // 一个常驻服务都没有的不写这条:那种整个开不了,原因已经在 `problem` 里
        let hasMore = !manifest.services.isEmpty && !(manifest.servers.isEmpty && manifest.skills.isEmpty)
        let later = hasMore ? ["它还带了工具或技能,这一版先不接"] : []
        return later + manifest.notices
    }

    static func fileKind(_ path: String) -> PluginFileKind? {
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
