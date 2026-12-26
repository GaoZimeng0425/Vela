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
}

/// 全机一份的权限设置:当前权限档 + 「始终允许」清单。
/// 干活 Agent 每次门控裁决现读(锁保护:actor 与主线程都能同步读);档位与清单都由组装根启动时读盘灌进来,
/// 变了之后由组装根落盘(`onChange`)。
public final class PermissionState: @unchecked Sendable {
    public enum Change: Sendable, Equatable {
        case mode(PermissionMode)
        /// 整份清单(加一条、撤销、整份替换都是它)
        case rules(Set<String>)
    }

    /// 各场对话里记下的同意(ADR-0025 第 9 节):两类 Agent、任务池与设置页拿同一个
    public let conversations = ConversationBook()

    private let lock = NSLock()
    private var current: PermissionMode
    private var rules: Set<String>
    /// 清单里的同意是对哪一份定义给的:规则键前缀(`mcp-tool:<server>/`)→ 定义的指纹
    private var stored: [String: String]
    private var listeners: [UUID: @Sendable (Change) -> Void] = [:]

    public init(mode: PermissionMode = .standard, alwaysRules: Set<String> = [], definitions: [String: String] = [:]) {
        current = mode
        rules = alwaysRules
        stored = definitions
    }

    public var definitions: [String: String] { lock.withLock { stored } }

    /// 现在的定义同记着的比:变了、没了、从没记过指纹的,清单里它名下的键撤掉,指纹换成现在这一份。
    /// `covering`:这次比的是哪一类前缀,别的不动。回撤掉的前缀
    @discardableResult
    public func reconcile(definitions now: [String: String], covering: (String) -> Bool) -> Set<String> {
        let (changed, dirty, snapshot) = lock.withLock {
            let ruled = rules.filter(covering).compactMap { key in key.firstIndex(of: "/").map { String(key[...$0]) } }
            let known = Set(ruled).union(stored.keys.filter(covering))
            let changed = known.filter { stored[$0] == nil || stored[$0] != now[$0] }
            let kept = rules.filter { key in !changed.contains { key.hasPrefix($0) } }
            let next = stored.filter { !covering($0.key) }.merging(now) { _, new in new }
            // 清单空着时指纹不单独落盘(下次记一条时一起写):清单没敢读的那次启动,不能盖掉原文件
            let dirty = kept != rules || (next != stored && !kept.isEmpty)
            rules = kept
            stored = next
            return (changed, dirty, kept)
        }
        // 指纹变了也要落盘,走清单变化这一路
        if dirty { notify(.rules(snapshot)) }
        return changed
    }

    public var mode: PermissionMode { lock.withLock { current } }

    /// 一次拿齐的档位与清单(裁决时用:分两次拿,中间被改了就对不上是按哪一份放的行)
    public struct Snapshot: Sendable, Equatable {
        public let mode: PermissionMode
        /// 「始终允许」清单的键(规则 id 的写法)
        public let rules: Set<String>
    }

    public func snapshot() -> Snapshot {
        lock.withLock { Snapshot(mode: current, rules: rules) }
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
            return true
        }
        if changed { notify(.rules(newRules)) }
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

    /// 加一条;已经在清单里返回 false、不通知
    @discardableResult
    public func allowAlways(_ key: String) -> Bool {
        let (added, snapshot) = lock.withLock { (rules.insert(key).inserted, rules) }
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
