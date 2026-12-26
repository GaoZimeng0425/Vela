import AgentCore
import Combine
import CryptoKit
import Darwin
import Foundation

/// 「始终允许」清单的落盘(ADR-0025):`~/.vela/always-allow.json`,app 自己写、只有自己能读写(600)。
///
/// 没有 run_script 的沙箱,一条命令就改得了这个文件,所以读的时候多两道关(文件那一道口径同 triggers.json):
/// - 打开后对同一个 fd 查——普通文件、属主是自己、权限只有自己能读写(mode & 077 == 0)、不超过大小上限——再从这个 fd 读,
///   查与读之间文件被换掉也读不到别的;
/// - 指纹:每次写完把文件内容的哈希记进 UserDefaults(和清单不在一处)。启动时对不上、或根本没有指纹的,整份不加载、
///   原文件改名留着并提示——在 Vela 之外改过(手改、别的程序改、从别处拷来)的清单不静默采用。
///
/// 有问题分两种收法:**读得了但不采用的**(指纹对不上、格式读不出)原文件改名留着,只提示这一次——不留在原处,
/// 等下一次写盘悄悄盖掉;**不敢读的**(属主不是自己、权限过宽、不是普通文件、太大)不碰,每次启动都提示,到用户处理为止。
///
/// 只在启动时读一次:运行中文件被改不生效;下一次 app 自己写清单,按内存里的整份覆盖回去,被改的部分就没了。
/// 已知局限:同一个用户身份下的进程知道这个做法的话,清单和指纹都能伪造。这道关挡的是手改与不懂行的注入,
/// 真正的边界要等沙箱(ADR-0025 第 6 节)。
///
/// 可以拿到后台线程写盘:`UserDefaults` 自身线程安全,只是 SDK 没标;这里对它的读写各是一句独立调用,没有跨调用的中间状态
struct AlwaysAllowStore: @unchecked Sendable {
    /// 清单文件的大小上限:几百条规则也远不到这么大,超了多半是放错了文件
    static let maxBytes = 64 * 1024
    /// 指纹在 UserDefaults 里的键(内容哈希)
    static let fingerprintKey = "vela.alwaysAllow.fingerprint"

    struct Loaded: Equatable, Sendable {
        /// 按字母排好的规则键
        var rules: [String] = []
        /// 同意是对哪一份定义给的(规则键前缀 → 指纹),见 `PermissionState.reconcile`
        var definitions: [String: String] = [:]
        /// 插件动作单独选的(直接允许的在 `rules` 里)
        var choices: [String: ActionPermission] = [:]
        /// 没加载(或没整份加载)的原因,要说给用户听;nil = 正常(包括还没有这个文件)
        var problem: String?
    }

    /// 文件的写法
    struct File: Codable, Equatable {
        var version = 1
        var rules: [String]
        var definitions: [String: String]?
        /// 按原文存:认不得的值只跳过那一格
        var choices: [String: String]?

        var knownChoices: [String: ActionPermission] {
            (choices ?? [:]).compactMapValues(ActionPermission.init(rawValue:))
        }
    }

    struct TooLarge: LocalizedError {
        var errorDescription: String? { "清单超过大小上限 \(AlwaysAllowStore.maxBytes) 字节,写下去下次读不回来" }
    }

    let url: URL
    /// 文件属主必须是它(测试可注入别的 uid 模拟「不是自己的文件」)
    let userID: uid_t
    let defaults: UserDefaults

    init(url: URL, userID: uid_t = getuid(), defaults: UserDefaults = .standard) {
        self.url = url
        self.userID = userID
        self.defaults = defaults
    }

    var fileName: String { url.lastPathComponent }

    /// 启动时读一遍。有问题就是空清单 + 原因(整份不采用,不拿半份)
    func load() -> Loaded {
        guard let read = RegularFile.read(url, maxBytes: Self.maxBytes, check: { [fileName, userID, url] info in
            guard info.st_uid == userID else { return "\(fileName) 的属主不是当前用户,里面有放行规则,不采用" }
            let mode = Int(info.st_mode) & 0o777
            guard mode & 0o077 == 0 else {
                return "\(fileName) 的权限是 \(String(mode, radix: 8)),别的用户也改得了,不采用;要改成只有自己能读写:chmod 600 \(url.path)"
            }
            return nil
        }) else { return missing() }

        let name = fileName
        let data: Data
        switch read {
        case .failure(let failure): return Loaded(problem: refused(nil, because: Self.describe(failure)))
        case .success(let bytes): data = bytes
        }

        // 读得了但不采用:与指纹对不上同样收——原文件改名留着(用户想看还看得到,不删),只提示这一次
        guard let file = try? JSONDecoder().decode(File.self, from: data) else {
            let keptAs = setAside()
            // 挪走了的指纹跟着清掉,不然下次启动当成文件没了
            if keptAs != nil { defaults.removeObject(forKey: Self.fingerprintKey) }
            return Loaded(problem: refused(keptAs, because: "\(name) 不是 Vela 写的清单格式,读不出"))
        }
        guard defaults.string(forKey: Self.fingerprintKey) == Self.fingerprint(of: data) else {
            // 对不上、或没记过指纹:不是 Vela 最后写下的那一份
            let keptAs = setAside()
            defaults.removeObject(forKey: Self.fingerprintKey)
            // 放宽的不采用;收紧的照收,整份丢反而更松。当场写回去,退出得早也不丢
            let tightened = file.knownChoices.filter { $0.value == .ask || $0.value == .deny }
            // 原文件挪不动(keptAs 为 nil)的不写:写就把它盖掉了
            if keptAs != nil, !tightened.isEmpty { try? save([], choices: tightened) }
            let note = tightened.isEmpty ? "" : "。插件动作里「每次都问」「不允许」照收"
            return Loaded(choices: tightened, problem: refused(keptAs,
                                                               because: "和 Vela 最后一次写下的不一致(在 Vela 之外改过,或不是这台机器上 Vela 写的)") + note)
        }
        return Loaded(rules: Set(file.rules).sorted(), definitions: file.definitions ?? [:], choices: file.knownChoices)
    }

    /// 没有这个文件:从没写过是空清单;写过(指纹还在)的要说一声,收紧的选法也跟着没了
    private func missing() -> Loaded {
        guard defaults.string(forKey: Self.fingerprintKey) != nil else { return Loaded() }
        defaults.removeObject(forKey: Self.fingerprintKey)
        return Loaded(problem: "「始终允许」清单 \(fileName) 不见了,这次按没有清单处理;插件动作里选的「每次都问」「不允许」也没了,要的话重新选")
    }

    /// 留底最多留这么多份:再多的删掉最旧的
    static let keptRejectedCopies = 5
    private static let rejectedPrefix = "always-allow.rejected-"

    /// 把不采用的那份挪开:改名成 `always-allow.rejected-<毫秒时间>-<随机后缀>.json`(时间在前,按文件名排就是按先后;
    /// 同一毫秒里挪两份靠随机后缀不撞名)。返回新文件名;挪不动返回 nil(文件留在原处,下次启动还会报)
    private func setAside() -> String? {
        let stamp = Int(Date().timeIntervalSince1970 * 1000)
        let aside = url.deletingLastPathComponent().appendingPathComponent(
            "\(Self.rejectedPrefix)\(stamp)-\(UUID().uuidString.prefix(8).lowercased()).json")
        guard (try? FileManager.default.moveItem(at: url, to: aside)) != nil else { return nil }
        Self.pruneRejectedCopies(in: aside.deletingLastPathComponent())
        return aside.lastPathComponent
    }

    /// 留底按文件名排(时间在前),只留最近几份
    private static func pruneRejectedCopies(in directory: URL) {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        let copies = names.filter { $0.hasPrefix(rejectedPrefix) && $0.hasSuffix(".json") }.sorted(by: >)
        for stale in copies.dropFirst(keptRejectedCopies) {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(stale))
        }
    }

    /// 整份写入(原子替换)并记下指纹
    func save(_ rules: [String], definitions: [String: String] = [:], choices: [String: ActionPermission] = [:]) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(File(rules: Set(rules).sorted(), definitions: definitions.isEmpty ? nil : definitions,
                                           choices: choices.isEmpty ? nil : choices.mapValues(\.rawValue)))
        guard data.count <= Self.maxBytes else { throw TooLarge() }
        try RegularFile.write(data, to: url)
        defaults.set(Self.fingerprint(of: data), forKey: Self.fingerprintKey)
    }

    static func fingerprint(of data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func refused(_ keptAs: String?, because reason: String) -> String {
        let tail = keptAs.map { ";原文件改名成 \($0) 留着" } ?? ""
        return "「始终允许」清单 \(fileName) 没有加载(\(reason)),这次按没有清单处理\(tail)。要恢复哪条,在审批卡上重新点「始终允许」"
    }

    private static func describe(_ failure: RegularFile.Failure) -> String {
        switch failure {
        case .unreadable(let reason): "读不出:\(reason)"
        case .notRegular: "不是普通文件"
        case .tooLarge(let limit): "超过大小上限 \(limit) 字节"
        case .refused(let reason): reason
        case .unwritable(let reason): "写不进:\(reason)"
        }
    }
}

/// 权限档的存取(ADR-0025):存在 UserDefaults,重启后接着用上次选的那一档。
/// 没存过、存的认不出,都按「标准」
struct PermissionModeStore: @unchecked Sendable {
    static let key = "vela.permission.mode"

    /// UserDefaults 本身线程安全,只是 SDK 没标
    let defaults: UserDefaults

    func load() -> PermissionMode {
        defaults.string(forKey: Self.key).flatMap(PermissionMode.init) ?? .standard
    }

    /// 从此每次换档都存下,不管从哪换的(对话窗口、手机)。在改动的那条线程上同步写,选完马上退出也不丢
    func follow(_ state: PermissionState) {
        state.onChange { [self, weak state] change in
            guard case .mode = change, let state else { return }
            defaults.set(state.mode.rawValue, forKey: Self.key)
        }
    }
}

/// 对话窗口与设置页共用的权限选项(ADR-0025):当前权限档 + 「始终允许」清单。
/// 真正生效的是 `state`(干活 Agent 每次门控裁决现读它);这里把它的变化发成界面刷新,并负责清单落盘。
/// 改动都只经这里进:选档、撤销一条、全部撤销;加一条是审批卡上点「始终允许」之后由执行器直接写进 `state`。
@MainActor
final class PermissionOptions: ObservableObject {
    /// 清单里的一行
    struct Rule: Identifiable, Equatable {
        let key: String
        let label: AlwaysRuleLabel
        var id: String { key }
    }

    /// 对话窗口上现选的权限档
    @Published private(set) var mode: PermissionMode
    /// 「始终允许」清单,按键排序
    @Published private(set) var rules: [Rule]

    /// 当前这场对话里同意过、拒绝过的,按记下的先后;换对话换成新的那份
    @Published private(set) var conversationEntries: [ConversationApprovals.Entry]

    let state: PermissionState
    /// nil = 不落盘(测试)
    private let store: AlwaysAllowStore?
    /// 有话要告诉用户时调(清单存不了盘)
    var onProblem: (@MainActor (String) -> Void)?
    /// 落盘排成一条队:后一次写排在后一次之后,最后落盘的是最后的状态
    private var writes: Task<Void, Never>?

    init(state: PermissionState, store: AlwaysAllowStore? = nil) {
        self.state = state
        self.store = store
        mode = state.mode
        rules = Self.rows(state.alwaysRules)
        conversationEntries = state.conversations.current.entries
        state.conversations.onChange { [weak self] in
            Task { @MainActor [weak self] in self?.reloadConversation() }
        }
        // 清单也可能被别处改(执行器在 actor 里加一条):跟着 state 走,不在这里另存一份
        state.onChange { [weak self] change in
            Task { @MainActor [weak self] in self?.apply(change) }
        }
    }

    /// 选档;立刻对之后的门控裁决生效(已经弹出的卡不动,照旧等用户点或超时)
    func select(_ mode: PermissionMode) {
        state.setMode(mode)
    }

    /// 撤销一条;对得上的动作下一次照旧弹审批卡
    func revoke(_ key: String) {
        state.revoke(key)
    }

    func revokeAll() {
        state.replaceAlwaysRules([])
    }

    /// 撤掉这场对话里记的一条;对得上的动作下一次照旧问
    func forgetInConversation(_ key: String) {
        state.conversations.current.forget(key)
    }

    func forgetConversation() {
        state.conversations.current.forgetAll()
    }

    private func reloadConversation() {
        conversationEntries = state.conversations.current.entries
    }

    private func apply(_ change: PermissionState.Change) {
        switch change {
        case .mode(let mode):
            self.mode = mode
        case .rules(let keys):
            rules = Self.rows(keys)
            persist()
        case .choices:
            persist()
        case .suggestions:
            break // 不落盘
        }
    }

    private func persist() {
        guard let store else { return }
        let snapshot = state.persisted
        let previous = writes
        // 落盘带 fsync,挪出主线程;仍排成一条队,后一次写排在后一次之后,最后落盘的是最后的状态
        writes = Task.detached(priority: .utility) { [weak self] in
            await previous?.value
            do {
                try store.save(Array(snapshot.rules), definitions: snapshot.definitions, choices: snapshot.choices)
            } catch {
                await self?.reportSaveFailure(error)
            }
        }
    }

    private func reportSaveFailure(_ error: any Error) {
        onProblem?("「始终允许」清单没能存盘,这次运行内照常生效、重启后会丢:\(error.localizedDescription)")
    }

    /// 等已排的落盘做完(测试与退出前用)
    func flushWrites() async {
        await writes?.value
    }

    private static func rows(_ keys: Set<String>) -> [Rule] {
        keys.sorted().map { Rule(key: $0, label: AlwaysRuleLabel.describe($0)) }
    }
}
