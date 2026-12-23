import Foundation
import Memory
import SecretVault

/// 密钥与引用的对换处(ADR-0040):进模型的文本在这里把密钥换成 `⟦secret:N⟧`,执行工具时在这里取回真值。
/// 所有 agent 共用一个:主 Agent 看到的引用写进派活说明,干活 Agent 照样解得开。
actor SecretMasker {
    /// 短于这么多字的密钥只在认得出的写法里换(`password=test`),不拿它去全文找一模一样的串——会误伤正常的词
    static let bareMatchMinimum = 8
    /// 一段文本最多认几遍:值里夹着别的密钥时,先换掉里面的,外面那层要再认一遍
    private static let passLimit = 4
    /// 真值里还夹着引用时最多往里解几层
    private static let nestingLimit = 4
    private static let cacheLimit = 4_000

    private let vault: any SecretVault
    private var refs: [String: SecretRef] = [:]
    /// 够长的、要全文找的,长的在前(短的可能是长的一截)
    private var bareValues: [String] = []
    /// 换过的文本:历史每次请求都整份重发,不重算。认出新密钥时清空——旧文本里可能有它的裸值
    private var cache: [String: String] = [:]

    init(vault: any SecretVault) {
        self.vault = vault
    }

    // MARK: - 真值 → 引用

    /// 把认得出的密钥换成引用;存不进金库的换成占位符——宁可模型用不了,也不把真值发出去
    func mask(_ text: String) async -> String {
        guard !text.isEmpty else { return text }
        if let known = cache[text] { return known }
        var stored = true
        for _ in 0..<Self.passLimit {
            let (result, unknown) = scan(text)
            if unknown.isEmpty {
                remember(result, for: text)
                return result
            }
            for value in unknown {
                guard await store(value) else { stored = false; break }
            }
            guard stored else { break }
        }
        return SecretRedactor.replacingSecrets(in: replacingBareValues(in: text), minimumConfidence: .high) { [refs] value in
            refs[value]?.text ?? SecretRedactor.placeholder
        }
    }

    /// 认一遍:认识的换成引用,没见过的记下来(先拿一个引用的样子占位,规则接着往下走的路子与真换时一样)
    private func scan(_ text: String) -> (result: String, unknown: [String]) {
        var unknown: [String] = []
        let result = SecretRedactor.replacingSecrets(in: replacingBareValues(in: text), minimumConfidence: .high) { [refs] value in
            if let ref = refs[value] { return ref.text }
            unknown.append(value)
            return SecretRef.openingMark + "1" + SecretRef.closingMark
        }
        return (result, unknown)
    }

    /// 见过的密钥单独出现时(命令把它 echo 出来、打字工具回报打了什么)没有键名可认,按原样找
    private func replacingBareValues(in text: String) -> String {
        bareValues.reduce(text) { current, value in
            guard let ref = refs[value], current.contains(value) else { return current }
            return current.replacingOccurrences(of: value, with: ref.text, options: .literal)
        }
    }

    private func store(_ value: String) async -> Bool {
        if refs[value] != nil { return true }
        do {
            let ref = try await vault.store(value, label: "对话里认出来的")
            // 等金库的时候别的文本可能也认出了它:先存好的那个算数
            guard refs[value] == nil else { return true }
            refs[value] = ref
            if value.count >= Self.bareMatchMinimum {
                bareValues = (bareValues + [value]).sorted { $0.count > $1.count }
            }
            cache = [:]
            return true
        } catch {
            return false
        }
    }

    private func remember(_ result: String, for text: String) {
        if cache.count >= Self.cacheLimit { cache = [:] }
        cache[text] = result
    }

    // MARK: - 引用 → 真值

    /// 取一个引用的真值;真值里还夹着引用的一并解开。金库里没有(Vela 重启过)为 nil
    func value(of ref: SecretRef) async -> String? {
        guard var value = (try? await vault.resolve(ref)) ?? nil else { return nil }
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

/// 引用对应的密钥不在了:金库里会话类的条目只活到 Vela 退出
struct SecretGone: Error, LocalizedError, Equatable {
    let refs: [SecretRef]

    var errorDescription: String? {
        "\(refs.map(\.text).joined(separator: "、")) 对应的密钥已经不在了(Vela 重启过就会这样),这一步没有执行。请用户把密钥再说一遍"
    }
}
