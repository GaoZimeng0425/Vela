import Foundation

/// 权限档(ADR-0025):干活 Agent 的调用按哪一档把关。用户在对话窗口上现选,重启后仍是上次选的;
/// 跟着 Agent 走:哪种来源开的轮、起头的任务(语音、打字、手机、Webhook、定时、任务结果)都一样按它(2026-12-24 用户定)。
/// 声明的次序就是选单里的次序(Mac 与手机同一份):从紧到松,越往下越开放
public enum PermissionMode: String, Sendable, Equatable, CaseIterable, Codable {
    /// 只读规划:只留只看不动的工具,其余不给——没有沙箱,保证不了一条命令只读,跑脚本整个不可用
    case readOnly
    /// 标准:规则表要确认的弹审批,其余直通,再叠上「始终允许」清单
    case standard
    /// 自动放行:只有高危的问,其余不问(规则表直接拒的照旧拒)
    case autoApprove

    public var title: String {
        switch self {
        case .standard: "标准"
        case .autoApprove: "自动放行"
        case .readOnly: "只读规划"
        }
    }

    /// 一句话说明(对话窗口的选择菜单、设置页、给主 Agent 的请求尾部共用)
    public var detail: String {
        switch self {
        case .standard: "要确认的动作弹审批卡,其余直接做"
        case .autoApprove: "只有高危动作才问,其余直接做"
        case .readOnly: "只看屏幕、读图、查控件、查应用、打开应用,别的都不做"
        }
    }

    /// Mac 上给用户看的那句。`detail` 同时发给手机、记在 proto/ 的对话夹具里,改它要连夹具一起重录
    public var macDetail: String {
        self == .readOnly ? "只看屏幕、读图、查控件、查应用、打开应用、搜索和读网页(搜索词和网址会发给联网服务),别的都不做" : detail
    }
}

/// 用户给插件的一个动作单独选的权限(ADR-0045 第 6 条),对所有 agent、所有来源一样
public enum ActionPermission: String, Sendable, Equatable, CaseIterable, Codable {
    /// 照权限档与名字高不高危走
    case follow
    /// 每次都问,不记
    case ask
    /// 不问,高危的也不问。就是「始终允许」清单里那一条
    case allow
    /// 不给 agent
    case deny
}

/// 全机一份的权限设置:当前权限档 + 「始终允许」清单 + 动作单独选的。
/// 干活 Agent 每次门控裁决现读(锁保护:actor 与主线程都能同步读);档位与清单都由组装根启动时读盘灌进来,
/// 变了之后由组装根落盘(`onChange`)。
public final class PermissionState: @unchecked Sendable {
    public enum Change: Sendable, Equatable {
        case mode(PermissionMode)
        /// 整份清单(加一条、撤销、整份替换都是它)
        case rules(Set<String>)
        /// 清单没变、用户给动作单独选的变了
        case choices
        /// 作者建议换了一批。不是用户的动作,也不落盘:清单没敢读的那次启动,不能因此盖掉原文件
        case suggestions
    }

    /// 要落盘的那几样,一次拿齐
    public struct Stored: Sendable, Equatable {
        public let rules: Set<String>
        public let definitions: [String: String]
        public let choices: [String: ActionPermission]

        public init(rules: Set<String> = [], definitions: [String: String] = [:], choices: [String: ActionPermission] = [:]) {
            self.rules = rules
            self.definitions = definitions
            self.choices = choices
        }
    }

    /// `reconcile` 的结果
    public struct Reconciliation: Sendable, Equatable {
        /// 名下同意被撤的前缀
        public let changed: Set<String>
        /// 因为定义变了(东西还在)而作废的放宽选法:键 → 原来选的
        public let voided: [String: ActionPermission]
    }

    /// 各场对话里记下的同意(ADR-0025 第 9 节):两类 Agent、任务池与设置页拿同一个
    public let conversations = ConversationBook()

    private let lock = NSLock()
    private var current: PermissionMode
    private var rules: Set<String>
    /// 清单里的同意是对哪一份定义给的:规则键前缀(`mcp-tool:<server>/`)→ 定义的指纹
    private var stored: [String: String]
    /// 单独选的里清单装不下的那几种:每次都问、不允许、盖过作者建议的跟随。直接允许只在 `rules` 里
    private var chosen: [String: ActionPermission]
    /// 作者建议的每次都问、不允许。不落盘,每次重扫插件时交进来
    private var suggested: [String: ActionPermission] = [:]
    private var listeners: [UUID: @Sendable (Change) -> Void] = [:]

    public init(mode: PermissionMode = .standard, alwaysRules: Set<String> = [], definitions: [String: String] = [:],
                choices: [String: ActionPermission] = [:]) {
        current = mode
        rules = alwaysRules
        stored = definitions
        chosen = choices.filter { !alwaysRules.contains($0.key) && $0.value != .allow }
    }

    public var definitions: [String: String] { lock.withLock { stored } }

    /// 要写盘的:定义指纹只带名下有清单条目或选法的那几份(内存里的全留着,卡挂着时比定义要用)
    public var persisted: Stored {
        lock.withLock {
            let keys = rules.union(chosen.keys)
            let backing = stored.filter { prefix, _ in keys.contains { $0.hasPrefix(prefix) } }
            return Stored(rules: rules, definitions: backing, choices: chosen)
        }
    }

    /// 现在的定义同记着的比:变了、没了、从没记过指纹的,它名下放宽的撤掉(清单里的、盖过作者建议的跟随),
    /// 指纹换成现在这一份。「每次都问」「不允许」留着,只有用户能删。
    /// `covering`:这次比的是哪一类前缀,别的不动。
    /// 只在撤掉了东西时落盘:放宽的留下来说明指纹没变,清单没敢读的那次启动也就不会盖掉原文件
    @discardableResult
    public func reconcile(definitions now: [String: String], covering: (String) -> Bool) -> Reconciliation {
        let (result, dirty, snapshot) = lock.withLock {
            let ruled = rules.union(chosen.keys).filter(covering)
                .compactMap { key in key.firstIndex(of: "/").map { String(key[...$0]) } }
            let known = Set(ruled).union(stored.keys.filter(covering))
            let changed = known.filter { stored[$0] == nil || stored[$0] != now[$0] }
            var voided: [String: ActionPermission] = [:]
            // 东西还在的才算「作废」,要说给用户听
            let void = { (key: String, choice: ActionPermission) in
                guard let prefix = changed.first(where: { key.hasPrefix($0) }) else { return false }
                if now[prefix] != nil { voided[key] = choice }
                return true
            }
            let kept = rules.filter { !void($0, .allow) }
            let choices = chosen.filter { $0.value != .follow || !void($0.key, .follow) }
            let dirty = kept != rules || choices != chosen
            rules = kept
            chosen = choices
            stored = stored.filter { !covering($0.key) }.merging(now) { _, new in new }
            return (Reconciliation(changed: changed, voided: voided), dirty, kept)
        }
        if dirty { notify(.rules(snapshot)) }
        return result
    }

    /// 东西被用户移除了:名下的全删,收紧的也删
    public func forget(prefix: String) {
        let (changed, snapshot) = lock.withLock {
            let (oldRules, oldChoices) = (rules, chosen)
            rules = rules.filter { !$0.hasPrefix(prefix) }
            chosen = chosen.filter { !$0.key.hasPrefix(prefix) }
            stored[prefix] = nil
            return (rules != oldRules || chosen != oldChoices, rules)
        }
        if changed { notify(.rules(snapshot)) }
    }

    // MARK: - 动作单独选的

    /// 整份替换作者建议(只收每次都问、不允许),回原来那一批
    @discardableResult
    public func suggest(_ suggestions: [String: ActionPermission]) -> [String: ActionPermission] {
        let next = suggestions.filter { $0.value == .ask || $0.value == .deny }
        let previous = lock.withLock {
            let previous = suggested
            suggested = next
            return previous
        }
        if previous != next { notify(.suggestions) }
        return previous
    }

    /// 这个键现在按哪一种算:清单里的就是直接允许,再看用户选的、作者建议的
    public func permission(of key: String) -> ActionPermission {
        snapshot().permission(key)
    }

    /// 改一个键的选法,唯一的入口:锁内一次改完,一个键同一时刻只有一种。
    /// `definedAs`:放宽时带上用户看到的那一份定义;记着的指纹(同一把锁里比)已经不是它就不改,回 false
    @discardableResult
    public func choose(_ permission: ActionPermission, for key: String,
                       definedAs seen: (prefix: String, fingerprint: String?)? = nil) -> Bool {
        let outcome: (ruled: Bool, changed: Bool, rules: Set<String>)? = lock.withLock {
            if let seen, stored[seen.prefix] == nil || stored[seen.prefix] != seen.fingerprint { return nil }
            let (oldRules, oldChoice) = (rules, chosen[key])
            rules.remove(key)
            chosen[key] = nil
            switch permission {
            case .allow: rules.insert(key)
            case .ask, .deny: chosen[key] = permission
            // 作者没建议别的,跟随就是没选过,不用记
            case .follow: if suggested[key] != nil { chosen[key] = .follow }
            }
            return (rules != oldRules, chosen[key] != oldChoice, rules)
        }
        guard let outcome else { return false }
        if outcome.ruled { notify(.rules(outcome.rules)) } else if outcome.changed { notify(.choices) }
        return true
    }

    public var mode: PermissionMode { lock.withLock { current } }

    /// 一次拿齐的档位与清单(裁决时用:分两次拿,中间被改了就对不上是按哪一份放的行)
    public struct Snapshot: Sendable, Equatable {
        public let mode: PermissionMode
        /// 「始终允许」清单的键(规则 id 的写法)
        public let rules: Set<String>
        /// 用户选的盖过作者建议的
        var choices: [String: ActionPermission] = [:]

        public func permission(_ key: String) -> ActionPermission {
            rules.contains(key) ? .allow : choices[key] ?? .follow
        }
    }

    public func snapshot() -> Snapshot {
        lock.withLock {
            Snapshot(mode: current, rules: rules, choices: suggested.merging(chosen) { _, own in own })
        }
    }

    public func setMode(_ mode: PermissionMode) {
        let changed = lock.withLock {
            guard current != mode else { return false }
            current = mode
            return true
        }
        if changed { notify(.mode(mode)) }
    }

    /// 「始终允许」清单的键(规则 id 的写法)
    public var alwaysRules: Set<String> { lock.withLock { rules } }

    /// 整份替换(启动读盘、设置页撤销与清空)
    public func replaceAlwaysRules(_ newRules: Set<String>) {
        let changed = lock.withLock {
            guard rules != newRules else { return false }
            rules = newRules
            chosen = chosen.filter { !newRules.contains($0.key) }
            return true
        }
        if changed { notify(.rules(newRules)) }
    }

    /// 撤销清单里的一条。锁内删:先读出来再整份写回,中间记下的会被盖掉
    public func revoke(_ key: String) {
        let (removed, snapshot) = lock.withLock { (rules.remove(key) != nil, rules) }
        if removed { notify(.rules(snapshot)) }
    }

    /// 撤掉键以这个开头的各条(MCP server 换了,同名的可能已是另一个东西)
    public func forgetAlways(prefix: String) {
        // 读、筛、写在同一把锁里:分两次拿,中间记下的同意会被旧的那份盖掉
        let (changed, kept) = lock.withLock {
            let kept = rules.filter { !$0.hasPrefix(prefix) }
            let changed = kept != rules
            rules = kept
            return (changed, kept)
        }
        if changed { notify(.rules(kept)) }
    }

    /// 审批卡上点「始终允许」加一条;已经在清单里返回 false、不通知。
    /// 这个动作现在是每次都问或不允许的(卡弹出之后改的),也不加
    @discardableResult
    public func allowAlways(_ key: String) -> Bool {
        let (added, snapshot) = lock.withLock {
            let choice = chosen[key] ?? suggested[key]
            guard choice != .ask, choice != .deny else { return (false, rules) }
            chosen[key] = nil
            return (rules.insert(key).inserted, rules)
        }
        if added { notify(.rules(snapshot)) }
        return added
    }

    /// 订阅变化(变了就同步调,调用方自己转到自己的线程);返回退订令牌
    @discardableResult
    public func onChange(_ listener: @escaping @Sendable (Change) -> Void) -> UUID {
        let token = UUID()
        lock.withLock { listeners[token] = listener }
        return token
    }

    public func removeListener(_ token: UUID) {
        _ = lock.withLock { listeners.removeValue(forKey: token) }
    }

    private func notify(_ change: Change) {
        let handlers = lock.withLock { Array(listeners.values) }
        handlers.forEach { $0(change) }
    }
}
