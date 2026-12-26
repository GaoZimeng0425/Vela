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
    /// 正在更新或移除的仓库。分开记:更新时开关照常能用,移除时不行
    @Published private(set) var busy: [PluginRepositoryID: RepositoryWork] = [:]

    enum RepositoryWork: Equatable {
        case updating, removing
    }

    /// 更新、移除之后给用户看的话,写在那个仓库底下
    @Published private(set) var notes: [PluginRepositoryID: [PluginNote]] = [:]
    @Published private(set) var saving = false
    /// 最近一次保存写进去了的话,存完是什么样(后面的步骤没成,弹窗还开着,按这一份接着比)
    private(set) var lastSaved: PluginInfo?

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
        // 没了的插件,原因跟着丢:同名的再加回来不该还挂着
        let present = Set(repositories.flatMap(\.plugins).map(\.id))
        if rowErrors.keys.contains(where: { !present.contains($0) }) {
            rowErrors = rowErrors.filter { present.contains($0.key) }
        }
    }

    func plugin(_ id: String) -> PluginInfo? {
        repositories.lazy.flatMap(\.plugins).first { $0.id == id }
    }

    /// 弹窗开着的工夫,要认可的那一份变了没有(命令、参数默认值都算在指纹里);
    /// `loosening`:改了放宽权限的,动作那些也不能变。自己正在存的时候不算:定义变是自己改的
    func changedSinceOpened(_ shown: PluginInfo, loosening: Bool = false) -> Bool {
        guard !saving, let now = plugin(shown.id) else { return false }
        return (shown.review != nil && now.fingerprint != shown.fingerprint)
            || (loosening && now.definition != shown.definition)
    }

    func isOn(_ plugin: PluginInfo) -> Bool { switching[plugin.id] ?? plugin.enabled }

    func setEnabled(_ enabled: Bool, plugin: String) async {
        guard switching[plugin] == nil else { return }
        switching[plugin] = enabled
        rowErrors[plugin] = nil
        let result = await plugins.setEnabled(enabled, plugin: plugin)
        // 先记原因再重读:插件已经没了的话,重读时一起丢掉
        if case .failure(let error) = result { rowErrors[plugin] = error.message }
        await refresh()
        switching[plugin] = nil
    }

    /// nil = 成了;否则是给弹窗看的原因
    func save(_ edit: PluginEdit, plugin: String) async -> String? {
        saving = true
        defer { saving = false }
        return await store(edit, plugin: plugin)
    }

    private func store(_ edit: PluginEdit, plugin id: String) async -> String? {
        lastSaved = nil
        let result = await plugins.save(edit, plugin: id)
        await refresh()
        if case .failure(let error) = result, !error.saved { return error.message }
        lastSaved = plugin(id)
        let plugin = id
        guard case .failure(let error) = result else {
            rowErrors[plugin] = nil
            return nil
        }
        return error.message
    }

    /// 拨开关时缺参数弹出来的那张:存好接着打开。nil = 都成了
    func saveAndEnable(_ edit: PluginEdit, plugin: String) async -> String? {
        // 盖住「存」和「打开」两步:中间松开的话确认键能再点一次
        saving = true
        defer { saving = false }
        if let failure = await store(edit, plugin: plugin) { return failure }
        let result = await plugins.setEnabled(true, plugin: plugin)
        await refresh()
        guard case .failure(let error) = result else { return nil }
        return "参数已经存好了,没打开成:\(error.message)"
    }

    func restart(_ plugin: String) async {
        await plugins.restart(plugin)
        await refresh()
    }

    func log(of plugin: String) async -> [String] {
        await plugins.log(of: plugin)
    }

    func update(_ repository: PluginRepositoryID) async {
        await working(on: repository, .updating) {
            switch await plugins.update(repository) {
            case .success(let change): PluginChangeText.notes(change)
            case .failure(let error): [PluginNote(text: error.message, isFailure: true)]
            }
        }
    }

    func remove(_ repository: PluginRepositoryID) async {
        await working(on: repository, .removing) {
            if case .failure(let error) = await plugins.remove(repository) {
                return [PluginNote(text: error.message, isFailure: true)]
            }
            return []
        }
    }

    private func working(on repository: PluginRepositoryID, _ kind: RepositoryWork,
                         _ work: () async -> [PluginNote]) async {
        guard busy[repository] == nil else { return }
        busy[repository] = kind
        notes[repository] = nil
        let lines = await work()
        await refresh()
        busy[repository] = nil
        notes[repository] = lines.isEmpty ? nil : lines
    }
}

/// 更新、添加之后的一行话;`names` 不空的,点开才看名字
struct PluginNote: Hashable {
    let text: String
    var names: [String] = []
    /// 没做成的原因:画成警告
    var isFailure = false
}

/// 加、更新、移除仓库时说给人听的话
enum PluginChangeText {
    /// 同一个原因、同一类不超过这么多个时直接写名字
    private static let namedLimit = 3
    /// 加了的、要移除的超过这么多个只写个数
    private static let listedLimit = 5

    static func notes(_ change: PluginRepositoryChange) -> [PluginNote] {
        var lines: [String] = []
        if change.alreadyLatest { lines.append("已经是最新的。") }
        if !change.added.isEmpty {
            let count = change.added.count
            lines.append(count > listedLimit ? "加了 \(count) 个插件" : "加了:\(change.added.joined(separator: "、"))")
        }
        if !change.missing.isEmpty { lines.append("仓库里没有它们了:\(change.missing.joined(separator: "、"))") }
        if !change.paused.isEmpty { lines.append("要跑的命令变了,先关上等你看一眼:\(change.paused.joined(separator: "、"))") }
        let notes = lines.map { PluginNote(text: $0) } + skipped(change.skipped)
        return notes.isEmpty ? [PluginNote(text: "没有变化。")] : notes
    }

    /// 合集仓库一跳就是几百个:按原因合并
    private static func skipped(_ skipped: [String: String]) -> [PluginNote] {
        Dictionary(grouping: skipped.keys.sorted()) { skipped[$0] ?? "" }
            .sorted { ($0.value.count, $0.value.first ?? "") < ($1.value.count, $1.value.first ?? "") }
            .map { reason, names in
                names.count <= namedLimit
                    ? PluginNote(text: "跳过了 \(names.joined(separator: "、")):\(reason)")
                    : PluginNote(text: "另有 \(names.count) 个跳过了:\(reason)", names: names)
            }
    }

    /// 「移除…」的确认:停掉哪几个、删掉什么、谁会用不了
    static func removal(_ repository: PluginRepositoryInfo, agentTitle: (String) -> String) -> String {
        let count = repository.plugins.count
        let names = count > listedLimit ? "这 \(count) 个插件" : repository.plugins.map(\.title).joined(separator: "、")
        let secrets = repository.plugins.reduce(0) { $0 + $1.stored.count }
        let them = count == 1 ? "它" : "它们"
        let keys = secrets > 0 ? "和钥匙串里的 \(secrets) 个密钥" : ""
        var lines = count == 0 ? [] : ["会停掉 \(names),把\(them)的插件目录移进废纸篓,删掉\(them)的参数\(keys)。"]
        let agents = Set(repository.plugins.flatMap(\.agents)).map(agentTitle).sorted()
        if !agents.isEmpty { lines.append("这些 agent 会用不了\(them):\(agents.joined(separator: "、"))。") }
        if case .folder(let path) = repository.id { lines.append("不会动这个文件夹:\(path)") }
        return lines.joined(separator: "\n")
    }
}
