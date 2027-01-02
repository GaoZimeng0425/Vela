import Foundation
import Memory
import SecretVault
import Synchronization

/// 密钥与引用的对换处(ADR-0040):进模型的文本在这里把密钥换成 `⟦secret:N⟧`,执行工具时在这里取回真值。
/// 所有 agent 共用一个:主 Agent 看到的引用写进派活说明,干活 Agent 照样解得开。
actor SecretMasker {
    /// 一段文本最多认几遍:值里夹着别的密钥时,先换掉里面的,外面那层要再认一遍
    private static let passLimit = 4
    /// 真值里还夹着引用时最多往里解几层
    private static let nestingLimit = 4
    private static let cacheLimit = 4_000
    /// 更长的不留(命令的整份输出):只会来一次
    private static let cachedLengthLimit = 32 * 1024

    /// 一段文本里最多新存这么多条,再多的换成占位符:请求日志里成千上万个令牌没有一条是用户要用的
    private static let newPerText = 50
    /// 一段文本里一次冒出这么多条新的,就当是日志里的,不像是用户要用的
    private static let bulkFrom = 6
    /// 扫的时候别处认出了新的就重扫,至多这么多回,之后在 actor 里扫一遍收尾
    private static let rescanLimit = 3

    private let vault: any SecretVault
    /// 写盘那一道也要查它,在锁里而不在 actor 里:写盘是同步的,等不了
    private nonisolated let shared = Mutex(KnownSecrets())
    private var known: KnownSecrets { shared.withLock { $0 } }
    /// 换过的文本:历史每次请求都整份重发,不重算。认出新密钥时,旧文本里含着它的那几条作废
    private var cache: [String: String] = [:]
    /// 上面那份是盯着几条的时候算的
    private var cacheRevision = 0
    /// 认出过几条新密钥:一份请求换到一半认出了新的,前面换过的部分要再来一遍
    private(set) var discoveries = 0
    /// 还没存、不知道几号的密钥先拿它占位;金库发不到这么大的号
    private static let standIn = SecretRef.openingMark + String(repeating: "9", count: 18) + SecretRef.closingMark

    var cachedCount: Int { cache.count }

    /// 测试用:每扫一遍叫一次(在扫的那条线程上)
    private let onScan: @Sendable (String) -> Void

    /// 上次启动存下的密钥,第一次用到时读回来盯着;读过就清成 nil
    private var restore: (@Sendable () -> [(ref: SecretRef, value: String)])?

    init(vault: any SecretVault, onScan: @escaping @Sendable (String) -> Void = { _ in },
         restore: (@Sendable () -> [(ref: SecretRef, value: String)])? = nil) {
        self.vault = vault
        self.onScan = onScan
        self.restore = restore
    }

    /// 重启后命令把存下的密钥 `echo` 出来,没有键名可认:先盯上才换得掉。满了先忘这些旧的
    private func restoreIfNeeded() {
        guard let restore else { return }
        self.restore = nil
        let saved = restore()
        shared.withLock { known in
            known = saved.reduce(known) { $0.adding($1.value, $1.ref, bulk: true) }
        }
    }

    /// 盯着 Vela 自己用的一条密钥:哪天它从命令输出里冒出来,没有键名、没有前缀也认得出。请求头的值按空格拆开盯,`Bearer` 不像密钥,自己会落选
    nonisolated func watch(_ value: String) {
        shared.withLock { known in
            known = value.split(separator: " ").reduce(known) { $0.watching(String($1)) }
        }
    }

    /// 不再盯这一条(插件进程退了,它的令牌作废):露过面、有了引用的照旧记着,但名单满了可以忘它
    nonisolated func unwatch(_ value: String) {
        shared.withLock { known in
            known = value.split(separator: " ").reduce(known) { $0.unwatching(String($1)) }
        }
    }

    // MARK: - 真值 → 引用

    /// 把认得出的密钥换成引用;存不进金库的换成占位符——宁可模型用不了,也不把真值发出去
    /// `bulk`:这段文字是外面送来的,里面认出的新密钥一律当成批的——名单满了先忘它们,挤不掉用户自己的
    func mask(_ text: String, bulk: Bool = false) async -> String {
        await mask(text, bulk: bulk, allowance: Allowance(Self.newPerText), caching: true)
    }

    /// 还能新存几条密钥:一条事件的几百个字符串合用一份
    final class Allowance: Sendable {
        private let left: Mutex<Int>

        init(_ count: Int) { left = Mutex(count) }

        var count: Int { left.withLock { $0 } }
        func take(_ used: Int) { left.withLock { $0 -= used } }
    }

    /// 事件的那一份额度
    static func eventAllowance() -> Allowance { Allowance(newPerText) }

    /// `caching`:换过的结果要不要留着(事件只来一次,几百个碎字符串只会把历史挤出去)
    /// `byCount`:一次冒出很多条新的也算成批;来源明确是用户自己的传 false
    func mask(_ text: String, bulk: Bool, allowance: Allowance, caching: Bool, byCount: Bool = true) async -> String {
        guard !text.isEmpty else { return text }
        restoreIfNeeded()
        if known.watchRevision != cacheRevision {
            cache = [:]
            cacheRevision = known.watchRevision
        }
        if let known = cache[text] { return known }
        var stored = true
        for _ in 0..<Self.passLimit {
            let (result, unknown) = await scanAside(text, allowance: allowance)
            if unknown.isEmpty {
                if caching { remember(result, for: text) }
                return result
            }
            for value in unknown {
                let many = byCount && unknown.count >= Self.bulkFrom
                guard await store(value, bulk: bulk || many) else { stored = false; break }
            }
            guard stored else { break }
            allowance.take(unknown.count)
        }
        return known.replacingBare(in: SecretRedactor.replacingSecrets(in: text, minimumConfidence: .high) { [known] value in
            Self.readsVariable(value) ? nil : known[value]?.text ?? SecretRedactor.placeholder
        }, hidingWatched: true)
    }

    /// 在 actor 外面扫:大段正文要扫很久,期间打字、语音、各个 agent 的请求不能都等它。
    /// 扫的是一份名单快照;回来时别处认出或盯上了新的,这份结果可能漏抹,换新快照重扫
    private func scanAside(_ text: String, allowance: Allowance) async -> (result: String, unknown: [String]) {
        for _ in 0..<Self.rescanLimit {
            let (snapshot, seen, budget, onScan) = (known, discoveries, allowance.count, onScan)
            let found = await Task.detached(priority: Task.currentPriority) {
                onScan(text)
                return Self.scan(text, with: snapshot, taking: budget)
            }.value
            if discoveries == seen, known.watchRevision == snapshot.watchRevision { return found }
        }
        onScan(text)
        return Self.scan(text, with: known, taking: allowance.count)
    }

    /// 认一遍:先按规则认(键名、前缀都还在原处),再在剩下的地方找见过的。认识的换成引用,没见过的记下来
    /// (先拿一个引用的样子占位,规则接着往下走的路子与真换时一样)
    private static func scan(_ text: String, with known: KnownSecrets,
                             taking budget: Int) -> (result: String, unknown: [String]) {
        var unknown: [String] = []
        let result = SecretRedactor.replacingSecrets(in: text, minimumConfidence: .high) { value in
            if let ref = known[value] { return ref.text }
            if readsVariable(value) { return nil }
            // 夹着占位的:里面那条存好之后,下一遍再认外面这层
            if value.contains(standIn) || unknown.contains(value) { return standIn }
            guard unknown.count < budget else { return SecretRedactor.placeholder }
            unknown.append(value)
            return standIn
        }
        // 盯着的露面了:也去领一个引用
        let surfaced = known.surfacing(in: result).filter { !unknown.contains($0) }
        return (known.replacingBare(in: result), unknown + surfaced)
    }

    /// 写盘前的最后一道:见过的密钥换成引用,再按规则抹。不管从哪条路混进来的(界面元素的名字、状态块),
    /// 见过的都不会明文落盘;规则只认得有键名、有前缀的
    nonisolated func redactForDisk(_ text: String) -> String {
        SecretRedactor.redact(shared.withLock { $0 }.replacingBare(in: text, hidingWatched: true))
    }

    /// 整个值就是 `$VELA_SECRET_1`:这是取密钥的写法,不是密钥。值里还有别的字就不算
    private static func readsVariable(_ value: String) -> Bool {
        // 先查字面:成千上万个值逐个跑正则很慢
        value.contains("VELA_SECRET_") && value.wholeMatch(of: /["']?((Bearer|Basic) )?\$\{?VELA_SECRET_[0-9]{1,18}\}?["']?/) != nil
    }

    private func store(_ value: String, bulk: Bool) async -> Bool {
        if known[value] != nil { return true }
        do {
            let ref = try await vault.store(value, label: "对话里认出来的")
            // 等金库的时候别的文本可能也认出了它:先存好的那个算数
            guard known[value] == nil else { return true }
            shared.withLock { $0 = $0.adding(value, ref, bulk: bulk) }
            discoveries += 1
            // 只有含着它(或它的一截)的要重算
            cache = cache.filter { !KnownSecrets.mentions(value, in: $0.key) }
            return true
        } catch {
            return false
        }
    }

    private func remember(_ result: String, for text: String) {
        guard text.utf8.count <= Self.cachedLengthLimit else { return }
        if cache.count >= Self.cacheLimit { cache = [:] }
        cache[text] = result
    }

    // MARK: - 引用 → 真值

    /// 取一个引用的真值;真值里还夹着引用的一并解开。金库里没有(过期清掉了)为 nil
    func value(of ref: SecretRef) async -> String? {
        restoreIfNeeded()
        guard var value = (try? await vault.resolve(ref)) ?? nil else { return nil }
        shared.withLock { [value] in $0 = $0.using(value) }
        for _ in 0..<Self.nestingLimit {
            let inner = SecretRef.all(in: value)
            guard !inner.isEmpty else { return value }
            guard case .found(let values) = await values(of: inner, nested: false) else { return nil }
            value = SecretRef.replacing(in: value) { values[$0] }
        }
        return SecretRef.all(in: value).isEmpty ? value : nil
    }

    enum Lookup {
        case found([SecretRef: String])
        case missing([SecretRef])
    }

    /// 取一批引用的真值;缺一个就报缺了哪些,不给一半
    func values(of refs: [SecretRef]) async -> Lookup {
        await values(of: refs, nested: true)
    }

    private func values(of refs: [SecretRef], nested: Bool) async -> Lookup {
        var found: [SecretRef: String] = [:]
        for ref in refs {
            found[ref] = nested ? await value(of: ref) : (try? await vault.resolve(ref)) ?? nil
        }
        let missing = refs.filter { found[$0] == nil }
        return missing.isEmpty ? .found(found) : .missing(missing)
    }
}

/// 引用对应的密钥不在了:会话类的条目超过 30 天没用会清掉,钥匙串存不进的只活到 Vela 退出
struct SecretGone: Error, LocalizedError, Equatable {
    let refs: [SecretRef]

    var errorDescription: String? {
        "\(refs.map(\.text).joined(separator: "、")) 对应的密钥已经不在了(太久没用会清掉),这一步没有执行。请用户把密钥再说一遍"
    }
}
