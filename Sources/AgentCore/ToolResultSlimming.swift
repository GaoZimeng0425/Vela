import Foundation
import SessionCore

/// 工具结果瘦身(不调模型,ADR-0024 4.8 第 4 条):记账达到触发线时,把模型历史里超过阈值的工具结果各追加一条
/// 短版(头尾预览 + 「完整内容见 #序号」),用 surface 替换盖住原结果(只盖那一条、只改内容,原结果仍在日志里)。
/// 一次把历史里所有超阈值的都瘦掉(DSH `ToolResultPruner.pruneSession` 同款),按模型视图顺序入账;
/// 刚到、模型还没看过的那条也不例外——不瘦它,这一次请求就可能撑爆窗口。
/// 记账用校准后的估算(`TokenEstimator.calibratedRequestTokens`,ADR-0026 第 3 节):日志里有带用量的回复时,
/// 按真实用量与估算之比现算缩放系数,不再按纯字符估算过早触发;没有锚点(旧记录、还没回报过)就是纯估算。
///
/// 「#序号」是事件序号:日志只追加、序号不重新编号,跨重启有效。
public struct ToolResultSlimming: Compacting {
    /// 瘦身规则:按 Unicode 码点计数(不会切开代理对),默认值同 DSH(8192 / 4096 / 1024)。
    public struct Rules: Sendable, Equatable {
        /// 工具结果正文超过这么多码点才瘦
        public let thresholdScalars: Int
        /// 短版留开头多少码点
        public let headScalars: Int
        /// 短版留结尾多少码点
        public let tailScalars: Int

        public init(thresholdScalars: Int = 8_192, headScalars: Int = 4_096, tailScalars: Int = 1_024) {
            self.thresholdScalars = max(1, thresholdScalars)
            self.headScalars = max(0, headScalars)
            self.tailScalars = max(0, tailScalars)
        }
    }

    /// 一次检查的结果:检查前后的记账数字、被瘦掉的原结果所在的事件序号。
    public struct Report: Sendable, Equatable {
        /// 检查前的估算(token)
        public let tokensBefore: Int
        /// 瘦身后重新记账(没瘦就等于 `tokensBefore`)
        public let tokensAfter: Int
        /// 做了瘦身检查:例行检查达到触发线,或模型接口报了上下文超长(没触发就什么也不做)
        public let triggered: Bool
        /// 被短版盖住的原结果所在的事件序号(按模型视图顺序)
        public let slimmedSeqs: [SessionSeq]
        /// 这次检查的原因(步边界例行 / 接口报超长 / 手动)
        public let reason: CompactionReason
        /// 瘦完仍达到触发线:该交给摘要了。一律按估算与触发线算——`.contextOverflow` 时也一样:
        /// 接口已经拒收过,估算却可能低于触发线(估算偏差),这时为 false 不代表下一次请求一定放得下
        public let stillOverTrigger: Bool
        /// 追加短版被日志校验拒了的原因(这次没瘦完,已经追加的短版照常算);正常为 nil
        public let failure: String?
    }

    public let budget: ContextBudget
    public let rules: Rules
    public let estimator: TokenEstimator

    public init(budget: ContextBudget, rules: Rules = Rules(), estimator: TokenEstimator = TokenEstimator()) {
        self.budget = budget
        self.rules = rules
        self.estimator = estimator
    }

    /// 压缩检查口:只瘦身。返回模型视图有没有变(瘦掉了条目)。
    public func compact(_ session: SessionLog, turn: Int?, envelope: RequestEnvelope, reason: CompactionReason) async -> Bool {
        check(session, envelope: envelope, reason: reason).slimmedSeqs.isEmpty == false
    }

    /// 记账 → 例行检查没到触发线就什么都不做;到了(或接口报超长)就瘦身、重新记账。
    public func check(_ session: SessionLog, envelope: RequestEnvelope, reason: CompactionReason = .stepBoundary) -> Report {
        let report = evaluate(session, envelope: envelope, reason: reason)
        Self.debugLog(report, budget: budget, estimator: estimator, session: session, envelope: envelope)
        return report
    }

    /// 记账(校准后;算不出系数就是纯估算)。
    func count(_ session: SessionLog, history: SessionHistory, envelope: RequestEnvelope) -> Int {
        (try? estimator.calibratedRequestTokens(session, history: history, envelope: envelope))
            ?? estimator.nextRequestTokens(history, envelope: envelope)
    }

    private func evaluate(_ session: SessionLog, envelope: RequestEnvelope, reason: CompactionReason) -> Report {
        let history = (try? SessionRequestAssembly.history(of: session, images: NoSessionImages())) ?? SessionHistory.empty
        let before = count(session, history: history, envelope: envelope)
        func unchanged(triggered: Bool, failure: String? = nil) -> Report {
            Report(tokensBefore: before, tokensAfter: before, triggered: triggered, slimmedSeqs: [],
                   reason: reason, stillOverTrigger: triggered && budget.reachesTrigger(before), failure: failure)
        }
        guard reason.ignoresTrigger || budget.reachesTrigger(before) else { return unchanged(triggered: false) }
        let candidates = slimCandidates(in: history, session: session)
        guard !candidates.isEmpty else { return unchanged(triggered: true) }
        var slimmed: [SessionSeq] = []
        var failure: String?
        for candidate in candidates {
            // 候选都来自同一份视图、各盖一条且互不相同,正常不会被拒;被拒说明日志被改坏,停下、把原因交出去
            do {
                try session.append(candidate.replacement,
                                   surfaceOp: .replace(startSeq: candidate.node, endSeq: candidate.node),
                                   sourceEventSeqs: [candidate.node])
                slimmed.append(candidate.node)
            } catch {
                failure = "\(error)"
                break
            }
        }
        if let failure { return Report(tokensBefore: before, tokensAfter: before, triggered: true, slimmedSeqs: slimmed,
                                       reason: reason, stillOverTrigger: true, failure: failure) }
        let afterHistory = (try? SessionRequestAssembly.history(of: session, images: NoSessionImages())) ?? history
        let after = count(session, history: afterHistory, envelope: envelope)
        return Report(tokensBefore: before, tokensAfter: after, triggered: true, slimmedSeqs: slimmed,
                      reason: reason, stillOverTrigger: budget.reachesTrigger(after), failure: nil)
    }

    /// 模型历史里该瘦的:原样追加的工具结果(短版本身不再瘦)、正文超阈值、短版确实更短。
    /// 短版只改内容:轮、步、消息 id、成败、`meta` 都取原结果的(日志校验只许改内容)。
    func slimCandidates(in history: SessionHistory, session: SessionLog) -> [(node: SessionSeq, replacement: SessionEventData)] {
        zip(history.seqs, history.items).compactMap { node, item in
            guard case .toolResult(_, _, let result) = item,
                  let event = session.eventAt(seq: node), case .toolResult(let data) = event.data,
                  event.surfaceOp == .append,
                  let short = shortVersion(of: result.detail, fullAt: node.value) else { return nil }
            var replacement = data
            replacement.message.content = [.text(TextBlock(text: short))]
            return (node, .toolResult(replacement))
        }
    }

    /// 短版正文:开头 + 「中间省略 N 字,完整内容见 #序号」+ 结尾。不超阈值、或短版不比原文短时返回 nil。
    func shortVersion(of detail: String, fullAt seq: Int) -> String? {
        let count = detail.unicodeScalars.count  // 先数,超阈值才建数组(多数结果到这里就返回)
        guard count > rules.thresholdScalars else { return nil }
        let scalars = Array(detail.unicodeScalars)
        let head = min(rules.headScalars, count)
        let tail = min(rules.tailScalars, count - head)
        let omitted = count - head - tail
        guard omitted > 0 else { return nil }
        let marker = "\n\n〔中间省略 \(omitted) 字,完整内容见 #\(seq)〕\n\n"
        let short = Self.text(scalars[..<head]) + marker + Self.text(scalars[(count - tail)...])
        return short.unicodeScalars.count < count ? short : nil
    }

    /// 调试打点(`VELA_DEBUG_EVENTS=1` 时写 stderr,与 `DebugLog.write` 同一开关):每次检查的记账前后数字,
    /// 用真会话看估算基线、校准系数。开关没开第一行就返回:系数要现算一整份锚点请求,主 Agent 每步都查一次,不值当
    private static func debugLog(_ report: Report, budget: ContextBudget, estimator: TokenEstimator,
                                 session: SessionLog, envelope: RequestEnvelope) {
        guard ProcessInfo.processInfo.environment["VELA_DEBUG_EVENTS"] == "1" else { return }
        let scale = try? estimator.calibrationScale(session, envelope: envelope)
        compactionDebugLog("\(report.reason) 估算 \(report.tokensBefore) → \(report.tokensAfter) / 触发线 \(budget.triggerTokens)"
            + (scale.map { " 系数 \(String(format: "%.2f", $0))" } ?? " 无锚点")
            + " 瘦 \(report.slimmedSeqs.map(\.value)) 仍超 \(report.stillOverTrigger)" + (report.failure.map { " 失败 \($0)" } ?? ""))
    }

    private static func text(_ scalars: ArraySlice<Unicode.Scalar>) -> String {
        var view = String.UnicodeScalarView()
        view.append(contentsOf: scalars)
        return String(view)
    }
}
