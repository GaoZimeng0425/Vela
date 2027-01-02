import Foundation
import SessionCore

/// 摘要压缩(调一次模型,ADR-0024 4.8 第 4–7 条):接在工具结果瘦身之后、同一个压缩口。
/// 例行检查瘦完仍达到触发线才做;接口报上下文超长、用户手动要压时瘦完一律再做(超长只重发一次,宁可多压)。
///
/// 做法:给模型的历史从尾往前留够窗口 `tailRatio`(默认 16%)的最近条目原样不动,切点往前挪到不以工具结果开头
/// (调用与结果不拆到两侧);切点之前的条目(开头 `openingKept` 条除外,它们原样留着)交给模型整理成八段检查点,日志里追加四步——
/// `compaction/start` → 摘要请求 → `compaction/summary` → 检查点(一条 user 消息,surface 替换盖住被压的那一段)→ `compaction/end`
/// (DSH region.ts 的同一段)。被压的条目仍在日志里,只是不再在给模型的历史里。
/// 摘要请求 = 系统提示词 + 工具定义 + 被压那段(与上一次请求同一份历史的前缀)+ 整理指令:前面逐字相同,命中前缀缓存。
///
/// 失败(出错、输出为空、八段不全、不比被压的原文小)重试一次;摘要请求自身报超长时对半再试,直到放得下或半段为空。
/// 再失败就带着完整历史继续:日志里只记开始与带原因的结束两条(警告),并打调试日志;任何情况下不偷偷丢历史。
/// 失败之后退避(`backoff`):这次运行里日志没再长够触发线的 10% 就不再试;例行那次是请求出错(网络等)时,
/// 紧接着的超长强制压缩放行一次。
public struct SummaryCompaction: Compacting {
    public let slimming: ToolResultSlimming
    /// 做摘要的模型(可单独配一个便宜的;组装根不配就用决策模型)
    public let model: any LanguageModel
    /// 记进压缩记录的模型名
    public let modelName: String?
    /// 原样保留的尾部占模型窗口的比例,取值 (0, 1)
    public let tailRatio: Double
    /// 记进压缩记录的提供方名(与请求头里的是同一个)
    public let providerName: String
    /// 折历史时取观察的图用
    public let images: any SessionImageStoring
    /// 历史开头原样留着、永远不盖的条数:干活 Agent 留 1(第一条是任务说明,转述一次就走样一次);主 Agent 不留
    public let openingKept: Int

    public init(slimming: ToolResultSlimming, model: any LanguageModel, modelName: String? = nil, tailRatio: Double = 0.16,
                providerName: String = "vela", images: any SessionImageStoring = NoSessionImages(), openingKept: Int = 0) {
        self.slimming = slimming
        self.model = model
        self.modelName = modelName
        self.tailRatio = tailRatio > 0 && tailRatio < 1 ? tailRatio : 0.16
        self.providerName = providerName
        self.images = images
        self.openingKept = max(0, openingKept)
    }

    public func compact(_ session: SessionLog, turn: Int?, envelope: RequestEnvelope, reason: CompactionReason) async -> Bool {
        let report = slimming.check(session, envelope: envelope, reason: reason)
        guard reason.ignoresTrigger || report.stillOverTrigger else { return !report.slimmedSeqs.isEmpty }
        let summarized = await summarize(session, turn: turn, envelope: envelope, reason: reason)
        return summarized || !report.slimmedSeqs.isEmpty
    }

    /// 切点之前的被压段:`covered` 是要盖住的条目的事件序号,`sent` 是摘要请求带的历史(按给模型看的顺序,开头含留着的开场,
    /// 模型得看到任务、前缀缓存也保得住)。面上夹在这些条目之间、不进模型历史的节点(被换下的旧观察)也在被盖的那一段里,
    /// 由 `shadowed(_:in:)` 按面上的位置算全。
    struct Region: Equatable {
        let covered: [SessionSeq]
        let sent: [ConversationItem]
        /// 被检查点换掉的那部分原文(`sent` 去掉开场):比大小、记 token 数只算它
        var replaced: ArraySlice<ConversationItem> { sent.suffix(covered.count) }
    }

    func history(of session: SessionLog) -> SessionHistory? {
        try? SessionRequestAssembly.history(of: session, images: images)
    }

    /// 按保留尾部切出被压段;`limit` 限定开场之后至多盖多少条(摘要请求超长时缩成前一半)。没东西可压返回 nil。
    func region(of history: SessionHistory, limit: Int? = nil) -> Region? {
        let estimator = slimming.estimator
        let keep = Int(Double(slimming.budget.windowTokens) * tailRatio)
        var cut = history.seqs.count
        var tail = 0
        while cut > 0, tail < keep {
            cut -= 1
            tail += estimator.tokens(of: history.items[cut])
        }
        if let limit { cut = min(cut, openingKept + limit) }
        cut = Self.pairBoundary(cut, items: history.items)
        guard cut > openingKept else { return nil }
        return Region(covered: Array(history.seqs[openingKept..<cut]), sent: Array(history.items[..<cut]))
    }

    /// 切点往前挪到不以工具结果开头:工具调用与它的结果不拆到两侧。
    static func pairBoundary(_ cut: Int, items: [ConversationItem]) -> Int {
        var cut = cut
        while cut > 0, cut < items.count, case .toolResult = items[cut] { cut -= 1 }
        return cut
    }

    /// 一次摘要尝试的结果。
    enum Attempt {
        case draft(String, TokenUsage?)
        case failed(String)
        case overflow
        case cancelled
    }

    private func summarize(_ session: SessionLog, turn: Int?, envelope: RequestEnvelope, reason: CompactionReason) async -> Bool {
        // 手动压缩不退避:用户明说要压(见 `CompactionReason.manual`)
        if reason != .manual, let wait = backoff(session, envelope: envelope, reason: reason) {
            compactionDebugLog("摘要退避中,这次不试:\(wait)")
            return false
        }
        guard let history = history(of: session), var region = region(of: history) else {
            compactionDebugLog("摘要:保留尾部之前没有可压的条目,带着完整历史继续")
            return false
        }
        // 开始记录当锁:摘要请求之前先落,读到有开始没结束的是上次没做完的锁。
        let compactionId = UUID().uuidString
        guard let start = try? session.append(.compactionStart(CompactionStartData(compactionId: compactionId, turn: turn))) else {
            return false
        }
        var retried = false
        var tries = 0
        while true {
            tries += 1
            switch await attempt(region, of: session, envelope: envelope) {
            case .cancelled:
                return false
            case .draft(let draft, let usage):
                return succeeded(session, turn: turn, start: start, region: region, draft: draft, usage: usage)
            case .overflow:
                // 摘要请求自身超长:对半再试,直到放得下或半段为空(空就不白发,判失败);调用与结果不拆
                guard let half = self.region(of: history, limit: region.covered.count / 2),
                      half.covered.count < region.covered.count else {
                    return failed(session, turn: turn, start: start, reason: reason,
                                  why: "摘要请求超出上下文窗口,对半到空仍放不下", tries: tries)
                }
                region = half
            case .failed(let why):
                if retried {
                    return failed(session, turn: turn, start: start, reason: reason, why: why, tries: tries)
                }
                retried = true
            }
        }
    }

    /// 请求本身出错(与内容无关)时失败原因的开头;退避据此给超长强制压缩放行一次。
    static let requestErrorPrefix = "出错:"
    /// 超长强制压缩那次失败时,结束记录的原因前面加的标记(例行那次失败的没有):退避据此认出「上一次也是超长那次」。
    static let overflowPrefix = "接口报上下文超长后的强制压缩:"

    /// 上次摘要失败后到日志再增长多少(占触发线的比例)才再试。
    public static let retryGrowthRatio = 0.1

    /// 摘要失败退避(反复白调模型、也反复记警告):最近一次压缩是失败的,且它在这次运行之内、
    /// 之后追加的消息不到触发线的 10%,就不再试——同一步里例行检查已失败、紧接着的超长强制压缩一般也不再试。
    /// 例外:例行那次失败是请求出错(网络抖动等,与内容无关),超长强制压缩放行一次(那次也失败就照常退避)。
    /// 返回不试的原因;该试返回 nil。
    func backoff(_ session: SessionLog, envelope: RequestEnvelope, reason: CompactionReason = .stepBoundary) -> String? {
        let events = session.snapshotEvents()
        guard let failure = events.lastIndex(where: {
            if case .compactionEnd(let end) = $0.data { return end.error != nil }
            return false
        }), case .compactionEnd(let end) = events[failure].data, let why = end.error else { return nil }
        if let runFirstSeq = envelope.runFirstSeq, failure < runFirstSeq { return nil }
        if reason == .contextOverflow, why.hasPrefix(Self.requestErrorPrefix) { return nil }
        let estimator = slimming.estimator
        let growth = events[events.index(after: failure)...].reduce(0) { total, event in
            total + (SessionRequestAssembly.item(of: event).map { estimator.tokens(of: $0) } ?? 0)
        }
        let needed = Int(Double(slimming.budget.triggerTokens) * Self.retryGrowthRatio)
        return growth >= needed ? nil : "上次失败(#\(failure))之后只增长约 \(growth) token,不到 \(needed)"
    }

    /// 被盖的那一段:面上从被压段第一条到最后一条(含两端)的全部节点。
    private func shadowed(_ region: Region, in session: SessionLog) throws -> [SessionSeq] {
        guard let first = region.covered.first, let last = region.covered.last else { return [] }
        let nodes = try session.surface().nodes
        guard let start = nodes.firstIndex(of: first), let end = nodes.firstIndex(of: last), start <= end else { return [] }
        return Array(nodes[start...end])
    }

    /// 摘要成功:摘要记录、检查点(盖住被压的那一段)、结束记录。
    private func succeeded(_ session: SessionLog, turn: Int?, start: SessionEvent, region: Region, draft: String,
                           usage: TokenUsage?) -> Bool {
        let tokens = region.replaced.reduce(0) { $0 + slimming.estimator.tokens(of: $1) }
        let checkpoint = CheckpointTemplate.render(draft)
        guard let first = region.covered.first, let last = region.covered.last, let compactionId = start.compactionId else {
            return false
        }
        do {
            let shadowed = try shadowed(region, in: session)
            // 逐字照 region.ts:766-769:sourceEventSeqs 是 [compaction/start, compaction/summary, …被盖的节点]。
            let summary = try session.append(.compactionSummary(CompactionSummaryData(
                compactionId: compactionId, summary: [.text(TextBlock(text: checkpoint))],
                shadowedRange: ShadowedRange(start: first, end: last), shadowedSeqs: shadowed,
                shadowedTokenCount: tokens, provider: providerName, model: modelName ?? "",
                usage: usage.map(SessionRequestAssembly.usage),
                rawOutput: [.text(TextBlock(text: draft))], llmStreamCall: true)))
            try session.append(.userMessage(UserMessage(id: UUID().uuidString, content: [.text(TextBlock(text: checkpoint))],
                                                        source: .user)),
                               surfaceOp: .replace(startSeq: first, endSeq: last),
                               sourceEventSeqs: [start.seq, summary.seq] + shadowed)
            try session.append(.compactionEnd(CompactionEndData(compactionId: compactionId, turn: turn)))
            compactionDebugLog("摘要:盖住 \(region.covered.count) 条(约 \(tokens) token)")
            return true
        } catch {
            compactionDebugLog("摘要失败(检查点入账被拒),带着完整历史继续:\(error)")
            _ = try? session.append(.compactionEnd(CompactionEndData(
                compactionId: compactionId, turn: turn, error: "检查点写不进会话日志:\(error)")))
            return false
        }
    }

    /// 失败(重试过一次,或超长对半到空):日志里只记带原因的结束(警告),带着完整历史继续。`tries`:实际发了几次请求。
    private func failed(_ session: SessionLog, turn: Int?, start: SessionEvent, reason: CompactionReason, why: String,
                        tries: Int) -> Bool {
        compactionDebugLog("摘要失败(共请求 \(tries) 次),带着完整历史继续:\(why)")
        // 超长强制压缩那次的原因前面加标记:退避据此认出「上一次失败也是超长那次」,不放行。
        let recorded = reason == .contextOverflow ? Self.overflowPrefix + why : why
        if let compactionId = start.compactionId {
            _ = try? session.append(.compactionEnd(CompactionEndData(compactionId: compactionId, turn: turn, error: recorded)))
        }
        return false
    }

    /// 发一次摘要请求并验收:输出非空、八段齐全、比被压的原文小。
    private func attempt(_ region: Region, of session: SessionLog, envelope: RequestEnvelope) async -> Attempt {
        let request = ModelRequest(system: envelope.system, items: region.sent + [.user(CheckpointTemplate.instruction)],
                                   tools: envelope.tools, runtimeContext: nil, sessionID: session.id)
        let draft: String
        let usage: TokenUsage?
        do {
            let reply = try await model.completeWithUsage(request)
            draft = reply.message.text.trimmingCharacters(in: .whitespacesAndNewlines)
            usage = reply.usage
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
        let original = region.replaced.reduce(0) { $0 + estimator.tokens(of: $1) }
        guard estimator.tokens(of: .user(CheckpointTemplate.render(draft))) < original else {
            return .failed("检查点不比被压的原文小")
        }
        return .draft(draft, usage)
    }
}

extension SessionEvent {
    /// 压缩事件的 `compactionId`;不是压缩事件为 nil。
    var compactionId: String? {
        switch data {
        case .compactionStart(let d): d.compactionId
        case .compactionSummary(let d): d.compactionId
        case .compactionEnd(let d): d.compactionId
        default: nil
        }
    }
}
