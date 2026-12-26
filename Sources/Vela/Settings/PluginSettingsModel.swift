import Combine
import Foundation

/// 「插件」页的数据:现有的仓库与插件,连同页上每个动作。页面只读它;改东西只经 `PluginControlling`
@MainActor
final class PluginSettingsModel: ObservableObject {
    @Published private(set) var repositories: [PluginRepositoryInfo] = []
    /// 开关拨了还没回话的:先按拨到的样子画,没成就拨回去
    @Published private(set) var switching: [String: Bool] = [:]
    /// 某个插件的开关没成的原因,写在它那一行
    @Published private(set) var rowErrors: [String: String] = [:]
    /// 正在更新或移除的仓库
    @Published private(set) var busy: Set<PluginRepositoryID> = []
    /// 更新、移除之后给用户看的话,写在那个仓库底下
    @Published private(set) var notes: [PluginRepositoryID: [String]] = [:]
    @Published private(set) var saving = false

    let plugins: any PluginControlling

    init(plugins: any PluginControlling) {
        self.plugins = plugins
    }

    /// 页面开着的时候跟着变。先订阅再读,读的工夫里变了的不会漏
    func watch() async {
        let changes = plugins.changes()
        await refresh()
        for await _ in changes { await refresh() }
    }

    func refresh() async {
        repositories = await plugins.overview()
    }

    func plugin(_ id: String) -> PluginInfo? {
        repositories.lazy.flatMap(\.plugins).first { $0.id == id }
    }

    func isOn(_ plugin: PluginInfo) -> Bool { switching[plugin.id] ?? plugin.enabled }

    func setEnabled(_ enabled: Bool, plugin: String) async {
        guard switching[plugin] == nil else { return }
        switching[plugin] = enabled
        rowErrors[plugin] = nil
        let result = await plugins.setEnabled(enabled, plugin: plugin)
        await refresh()
        switching[plugin] = nil
        if case .failure(let error) = result { rowErrors[plugin] = error.message }
    }

    /// nil = 成了;否则是给弹窗看的原因
    func save(_ edit: PluginEdit, plugin: String) async -> String? {
        saving = true
        defer { saving = false }
        let result = await plugins.save(edit, plugin: plugin)
        await refresh()
        guard case .failure(let error) = result else {
            rowErrors[plugin] = nil
            return nil
        }
        return error.message
    }

    func restart(_ plugin: String) async {
        await plugins.restart(plugin)
        await refresh()
    }

    func log(of plugin: String) async -> [String] {
        await plugins.log(of: plugin)
    }

    func update(_ repository: PluginRepositoryID) async {
        await working(on: repository) {
            switch await plugins.update(repository) {
            case .success(let change): PluginChangeText.lines(change)
            case .failure(let error): [error.message]
            }
        }
    }

    func remove(_ repository: PluginRepositoryID) async {
        await working(on: repository) {
            if case .failure(let error) = await plugins.remove(repository) { return [error.message] }
            return []
        }
    }

    private func working(on repository: PluginRepositoryID, _ work: () async -> [String]) async {
        guard !busy.contains(repository) else { return }
        busy.insert(repository)
        notes[repository] = nil
        let lines = await work()
        await refresh()
        busy.remove(repository)
        notes[repository] = lines.isEmpty ? nil : lines
    }
}

/// 加、更新、移除仓库时说给人听的话
enum PluginChangeText {
    static func lines(_ change: PluginRepositoryChange) -> [String] {
        var lines: [String] = []
        if change.alreadyLatest { lines.append("已经是最新的。") }
        if !change.added.isEmpty { lines.append("加了:\(change.added.joined(separator: "、"))") }
        if !change.missing.isEmpty { lines.append("仓库里没有它们了:\(change.missing.joined(separator: "、"))") }
        if !change.paused.isEmpty { lines.append("要跑的命令变了,先关上等你看一眼:\(change.paused.joined(separator: "、"))") }
        lines += change.skipped.sorted { $0.key < $1.key }.map { "跳过了 \($0.key):\($0.value)" }
        return lines.isEmpty ? ["没有变化。"] : lines
    }

    /// 「移除…」的确认:停掉哪几个、删掉什么、谁会用不了
    static func removal(_ repository: PluginRepositoryInfo, agentTitle: (String) -> String) -> String {
        let names = repository.plugins.map(\.title).joined(separator: "、")
        let secrets = repository.plugins.reduce(0) { $0 + $1.stored.count }
        var lines = names.isEmpty ? [] : ["会停掉 \(names),删掉它们的参数" + (secrets > 0 ? "和存在钥匙串里的 \(secrets) 个密钥。" : "。")]
        let agents = Set(repository.plugins.flatMap(\.agents)).map(agentTitle).sorted()
        if !agents.isEmpty { lines.append("这些 agent 会用不了:\(agents.joined(separator: "、"))。") }
        if case .folder(let path) = repository.id { lines.append("不会动这个文件夹:\(path)") }
        return lines.joined(separator: "\n")
    }
}
