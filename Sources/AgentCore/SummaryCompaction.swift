import Foundation

/// 摘要压缩(调一次模型,ADR-0024 4.8 第 4–7 条):接在工具结果瘦身之后、同一个压缩口。
/// 例行检查瘦完仍达到触发线才做;接口报上下文超长、用户手动要压时瘦完一律再做(超长只重发一次,宁可多压)。
///
/// 做法:模型视图从尾往前留够窗口 `tailRatio`(默认 16%)的最近条目原样不动,切点往前挪到不以工具结果开头
/// (调用与结果不拆到两侧);切点之前的全部视图条目交给模型整理成八段检查点,账尾追加四条——
/// `compaction-start` → `compaction-summary`(留底)→ 检查点(user 角色,replace,显式引用留底)→ `compaction-end`。
/// 摘要请求 = 系统提示词 + 工具定义 + 被压那段(与上一次请求同一份投影的前缀)+ 整理指令:前面逐字相同,命中前缀缓存。
///
/// 失败(出错、输出为空、八段不全、不比被压的原文小)重试一次;摘要请求自身报超长时对半再试,直到放得下或半段为空。
/// 再失败就带着完整历史继续:账上只记开始与带原因的结束两条(警告),并打调试日志;任何情况下不偷偷丢历史。
/// 失败之后退避(`backoff`):这次运行里账没再长够触发线的 10% 就不再试;例行那次是请求出错(网络等)时,
/// 紧接着的超长强制压缩放行一次。
public struct SummaryCompaction: Compacting {
    public let slimming: ToolResultSlimming
    /// 做摘要的模型(可单独配一个便宜的;组装根不配就用决策模型)
    public let model: any LanguageModel
    /// 记进留底的模型名
    public let modelName: String?
    /// 原样保留的尾部占模型窗口的比例,取值 (0, 1)
    public let tailRatio: Double

    public init(slimming: ToolResultSlimming, model: any LanguageModel, modelName: String? = nil, tailRatio: Double = 0.16) {
        self.slimming = slimming
        self.model = model
        self.modelName = modelName
        self.tailRatio = tailRatio > 0 && tailRatio < 1 ? tailRatio : 0.16
    }

    public func compact(_ ledger: Conversation, envelope: RequestEnvelope, reason: CompactionReason) async -> Conversation {
        let report = slimming.check(ledger, envelope: envelope, reason: reason)
        guard reason.ignoresTrigger || report.stillOverTrigger else { return report.ledger }
        return await summarize(report.ledger, envelope: envelope, reason: reason)
    }

    /// 切点之前的被压段:视图条目(按视图顺序,含已被观察规则挡在请求外的旧观察)与发给模型的那几条。
    struct Region: Equatable {
        let covered: [Int]
        let sent: [ConversationItem]
    }

    /// 按保留尾部切出被压段;`limit` 限定只在视图前多少条里切(摘要请求超长时缩成前一半)。没东西可压返回 nil。
    func region(of ledger: Conversation, limit: Int? = nil) -> Region? {
        let viewSeqs = ledger.modelViewSeqs
        let projection = ledger.modelProjection()
        let sentItems = Dictionary(uniqueKeysWithValues: projection.map { ($0.seq, $0.item) })
        let estimator = slimming.estimator
        let keep = Int(Double(slimming.budget.windowTokens) * tailRatio)
        var cut = viewSeqs.count
        var tail = 0
        while cut > 0, tail < keep {
            cut -= 1
            tail += sentItems[viewSeqs[cut]].map { estimator.tokens(of: $0) } ?? 0
        }
        if let limit { cut = min(cut, limit) }
        cut = Self.pairBoundary(cut, viewSeqs: viewSeqs, ledger: ledger)
        guard cut > 0 else { return nil }
        let covered = Array(viewSeqs[..<cut])
        let sent = covered.compactMap { sentItems[$0] }
        // 被压段里全是被观察规则挡在请求外的旧观察:发出去模型什么也看不到,不白发
        return sent.isEmpty ? nil : Region(covered: covered, sent: sent)
    }

    /// 切点往前挪到不以工具结果开头:工具调用与它的结果不拆到两侧。
    static func pairBoundary(_ cut: Int, viewSeqs: [Int], ledger: Conversation) -> Int {
        var cut = cut
        while cut > 0, cut < viewSeqs.count, case .toolResult = ledger.entry(at: viewSeqs[cut])?.item { cut -= 1 }
        return cut
    }

    /// 一次摘要尝试的结果。
    enum Attempt {
        case draft(String)
        case failed(String)
        case overflow
        case cancelled
    }

    private func summarize(_ ledger: Conversation, envelope: RequestEnvelope, reason: CompactionReason) async -> Conversation {
        // 手动压缩不退避:用户明说要压(见 `CompactionReason.manual`)
        if reason != .manual, let wait = backoff(ledger, envelope: envelope, reason: reason) {
            compactionDebugLog("摘要退避中,这次不试:\(wait)")
            return ledger
        }
        guard var region = region(of: ledger) else {
            compactionDebugLog("摘要:保留尾部之前没有可压的条目,带着完整历史继续")
            return ledger
        }
        var retried = false
        var tries = 0
        while true {
            tries += 1
            switch await attempt(region, envelope: envelope) {
            case .cancelled:
                return ledger
            case .draft(let draft):
                return succeeded(ledger, region: region, draft: draft, reason: reason, tries: tries)
            case .overflow:
                // 摘要请求自身超长:对半再试,直到放得下或半段为空(空就不白发,判失败);调用与结果不拆
                guard let half = self.region(of: ledger, limit: region.covered.count / 2),
                      half.covered.count < region.covered.count else {
                    return failed(ledger, reason: reason, why: "摘要请求超出上下文窗口,对半到空仍放不下", tries: tries)
                }
                region = half
            case .failed(let why):
                if retried { return failed(ledger, reason: reason, why: why, tries: tries) }
                retried = true
            }
        }
    }

    /// 请求本身出错(与内容无关)时失败原因的开头;退避据此给超长强制压缩放行一次。
    static let requestErrorPrefix = "出错:"

    /// 上次摘要失败后到账再增长多少(占触发线的比例)才再试。
    public static let retryGrowthRatio = 0.1

    /// 摘要失败退避(反复白调模型、也反复记警告):最近一次压缩是失败的,且它在这次运行之内、
    /// 之后入账的条目不到触发线的 10%,就不再试——同一步里例行检查已失败、紧接着的超长强制压缩一般也不再试。
    /// 例外:例行那次失败是请求出错(网络抖动等,与内容无关),超长强制压缩放行一次(那次也失败就照常退避)。
    /// 返回不试的原因;该试返回 nil。
    func backoff(_ ledger: Conversation, envelope: RequestEnvelope, reason: CompactionReason = .stepBoundary) -> String? {
        guard let failure = ledger.latestCompactionEnd, let why = failure.end.failure else { return nil }
        if let runFirstSeq = envelope.runFirstSeq, failure.seq < runFirstSeq { return nil }
        if reason == .contextOverflow, why.hasPrefix(Self.requestErrorPrefix),
           case .compactionStart(let start)? = ledger.entry(at: failure.seq - 1)?.kind, start.reason != .contextOverflow {
            return nil
        }
        let estimator = slimming.estimator
        let growth = ledger.entries.reduce(0) { total, entry in
            guard entry.seq > failure.seq, let item = entry.item else { return total }
            return total + estimator.tokens(of: item)
        }
        let needed = Int(Double(slimming.budget.triggerTokens) * Self.retryGrowthRatio)
        return growth >= needed ? nil : "上次失败(#\(failure.seq))之后只增长约 \(growth) token,不到 \(needed)"
    }

    private func succeeded(_ ledger: Conversation, region: Region, draft: String, reason: CompactionReason, tries: Int) -> Conversation {
        var log = ledger
        log.appendUnchecked(.compactionStart(CompactionStart(reason: reason)))
        let tokens = region.sent.reduce(0) { $0 + slimming.estimator.tokens(of: $1) }
        do {
            try log.appendReplacement(.user(CheckpointTemplate.render(draft)), covering: region.covered,
                                      summary: SummaryProvenance(tokensBefore: tokens, model: modelName, draft: draft))
            log.appendUnchecked(.compactionEnd(CompactionEnd(viewFloorSeq: log.viewFloorSeq)))
            compactionDebugLog("摘要:盖住 \(region.covered.count) 条(约 \(tokens) token)")
            return log
        } catch {
            return failed(ledger, reason: reason, why: "检查点入账被拒:\(error)", tries: tries)
        }
    }

    /// 失败(重试过一次,或超长对半到空):账上只记开始与带原因的结束(警告),带着完整历史继续。`tries`:实际发了几次请求。
    private func failed(_ ledger: Conversation, reason: CompactionReason, why: String, tries: Int) -> Conversation {
        compactionDebugLog("摘要失败(共请求 \(tries) 次),带着完整历史继续:\(why)")
        var log = ledger
        log.appendUnchecked(.compactionStart(CompactionStart(reason: reason)))
        log.appendUnchecked(.compactionEnd(CompactionEnd(failure: why)))
        return log
    }

    /// 发一次摘要请求并验收:输出非空、八段齐全、比被压的原文小。
    private func attempt(_ region: Region, envelope: RequestEnvelope) async -> Attempt {
        let request = ModelRequest(system: envelope.system, items: region.sent + [.user(CheckpointTemplate.instruction)],
                                   tools: envelope.tools, runtimeContext: nil)
        let draft: String
        do {
            draft = try await model.complete(request).text.trimmingCharacters(in: .whitespacesAndNewlines)
        } catch is CancellationError {
            return .cancelled
        } catch is ContextWindowExceeded {
            compactionDebugLog("摘要请求超出上下文窗口(被压 \(region.covered.count) 条)")
            return .overflow
        } catch {
            if Task.isCancelled { return .cancelled }
            compactionDebugLog("摘要请求出错:\(error.localizedDescription)")
            return .failed(Self.requestErrorPrefix + error.localizedDescription)
        }
        guard !draft.isEmpty else { return .failed("输出为空") }
        guard CheckpointTemplate.hasAllSections(draft) else { return .failed("八段不全(可能被截断)") }
        let estimator = slimming.estimator
        let original = region.sent.reduce(0) { $0 + estimator.tokens(of: $1) }
        guard estimator.tokens(of: .user(CheckpointTemplate.render(draft))) < original else {
            return .failed("检查点不比被压的原文小")
        }
        return .draft(draft)
    }
}
