import Foundation

/// 工具结果瘦身(不调模型,ADR-0024 4.8 第 4 条):记账达到触发线时,把模型视图里超过阈值的工具结果
/// 各追加一条短版(头尾预览 + 「完整内容见 #序号」),标记 replace 盖住原条目(只盖一条)。
/// 只追加:原条目仍在账上、仍在原样投影里;重新记账后的数字在 `Report` 里,仍超触发线的交给摘要(第 3 步)。
/// 一次把视图里所有超阈值的都瘦掉(DSH `ToolResultPruner.pruneSession` 同款),按视图顺序入账;
/// 刚到、模型还没看过的那条也不例外——不瘦它,这一次请求就可能撑爆窗口。
public struct ToolResultSlimming: Compacting {
    /// 瘦身规则:按 Unicode 码点计数(不会切开代理对),默认值同 DSH(8192 / 4096 / 1024)。
    public struct Rules: Sendable, Equatable {
        /// 工具结果正文超过这么多码点才瘦
        public let thresholdChars: Int
        /// 短版留开头多少码点
        public let headChars: Int
        /// 短版留结尾多少码点
        public let tailChars: Int

        public init(thresholdChars: Int = 8_192, headChars: Int = 4_096, tailChars: Int = 1_024) {
            self.thresholdChars = max(1, thresholdChars)
            self.headChars = max(0, headChars)
            self.tailChars = max(0, tailChars)
        }
    }

    /// 一次检查的结果:检查之后的账、前后的记账数字、被瘦掉的原条目序号。
    public struct Report: Sendable, Equatable {
        public let ledger: Conversation
        /// 检查前的估算(token)
        public let tokensBefore: Int
        /// 瘦身后重新记账(没瘦就等于 `tokensBefore`)
        public let tokensAfter: Int
        /// 达到了触发线(没达到就什么也不做)
        public let triggered: Bool
        /// 被短版盖住的原条目序号(按模型视图顺序)
        public let slimmedSeqs: [Int]
        /// 瘦完仍达到触发线:该交给摘要了
        public let stillOverTrigger: Bool
    }

    public let budget: ContextBudget
    public let rules: Rules
    public let estimator: TokenEstimator

    public init(budget: ContextBudget, rules: Rules = Rules(), estimator: TokenEstimator = TokenEstimator()) {
        self.budget = budget
        self.rules = rules
        self.estimator = estimator
    }

    public func compact(_ ledger: Conversation, preamble: RequestPreamble) async -> Conversation {
        check(ledger, preamble: preamble).ledger
    }

    /// 记账 → 没到触发线原样交回;到了就瘦身、重新记账。
    public func check(_ ledger: Conversation, preamble: RequestPreamble) -> Report {
        let before = estimator.requestTokens(ledger, preamble: preamble)
        guard budget.reachesTrigger(before) else {
            return Report(ledger: ledger, tokensBefore: before, tokensAfter: before, triggered: false,
                          slimmedSeqs: [], stillOverTrigger: false)
        }
        let candidates = slimCandidates(in: ledger)
        // 候选都来自同一份视图、各盖一条且互不相同,批量追加不会失败;万一失败(账被改坏)宁可不瘦
        guard !candidates.isEmpty, let slimmed = try? ledger.appendingSingleReplacements(candidates) else {
            return Report(ledger: ledger, tokensBefore: before, tokensAfter: before, triggered: true,
                          slimmedSeqs: [], stillOverTrigger: true)
        }
        let after = estimator.requestTokens(slimmed, preamble: preamble)
        return Report(ledger: slimmed, tokensBefore: before, tokensAfter: after, triggered: true,
                      slimmedSeqs: candidates.map(\.covered), stillOverTrigger: budget.reachesTrigger(after))
    }

    /// 模型视图里该瘦的:append 起源的工具结果(短版本身不再瘦)、正文超阈值、短版确实更短。
    func slimCandidates(in ledger: Conversation) -> [(covered: Int, item: ConversationItem)] {
        let original = Set(ledger.entries.compactMap { entry -> Int? in
            guard case .item(_, .append) = entry.kind else { return nil }
            return entry.seq
        })
        return LedgerFolding.model(ledger.entries).view.compactMap { slot in
            guard original.contains(slot.seq), case .toolResult(let callID, let name, let result) = slot.item,
                  let short = shortVersion(of: result.detail, fullAt: slot.seq) else { return nil }
            let slim = ToolResult(ok: result.ok, detail: short, effect: result.effect)
            return (slot.seq, .toolResult(callID: callID, name: name, result: slim))
        }
    }

    /// 短版正文:开头 + 「中间省略 N 字,完整内容见 #序号」+ 结尾。不超阈值、或短版不比原文短时返回 nil。
    func shortVersion(of detail: String, fullAt seq: Int) -> String? {
        let scalars = Array(detail.unicodeScalars)
        guard scalars.count > rules.thresholdChars else { return nil }
        let head = min(rules.headChars, scalars.count)
        let tail = min(rules.tailChars, scalars.count - head)
        let omitted = scalars.count - head - tail
        guard omitted > 0 else { return nil }
        let marker = "\n\n〔中间省略 \(omitted) 字,完整内容见 #\(seq)〕\n\n"
        let short = Self.text(scalars[..<head]) + marker + Self.text(scalars[(scalars.count - tail)...])
        return short.unicodeScalars.count < scalars.count ? short : nil
    }

    private static func text(_ scalars: ArraySlice<Unicode.Scalar>) -> String {
        var view = String.UnicodeScalarView()
        view.append(contentsOf: scalars)
        return String(view)
    }
}
