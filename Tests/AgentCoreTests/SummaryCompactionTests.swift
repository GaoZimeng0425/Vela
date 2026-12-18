import Foundation
import Testing
@testable import AgentCore

/// 摘要压缩(ADR-0024 4.8 第 4–7 条):瘦身之后仍超线才做;四条按序;保留尾部、不拆调用与结果;
/// 失败重试一次再降级;摘要请求与上一次请求前缀逐字相同;按账复原的历史请求与当时发出的逐字相同。
@Suite("摘要压缩", .timeLimit(.minutes(1)))
struct SummaryCompactionTests {
    /// 按剧本回复摘要(用完重复最后一条),记下每次请求。
    final class DraftModel: LanguageModel, @unchecked Sendable {
        private let lock = NSLock()
        private var script: [Result<String, Error>]
        private var seen: [ModelRequest] = []
        private let timeline: Timeline?
        init(_ script: [Result<String, Error>], timeline: Timeline? = nil) {
            self.script = script
            self.timeline = timeline
        }
        func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, Error> {
            timeline?.note("summary")
            let next = lock.withLock {
                seen.append(request)
                return script.count > 1 ? script.removeFirst() : script[0]
            }
            return AsyncThrowingStream {
                switch next {
                case .success(let text): $0.yield(.done(AssistantMessage(text: text))); $0.finish()
                case .failure(let error): $0.finish(throwing: error)
                }
            }
        }
        var requests: [ModelRequest] { lock.withLock { seen } }
    }

    struct Boom: Error {}

    /// 两个模型共用的调用先后(摘要请求排在第几次决策请求之后)。
    final class Timeline: @unchecked Sendable {
        private let lock = NSLock()
        private var events: [String] = []
        func note(_ event: String) { lock.withLock { events.append(event) } }
        var all: [String] { lock.withLock { events } }
    }

    static let goodDraft = CheckpointTemplate.sections.enumerated().map { "## \($0.offset + 1). \($0.element)\n无" }.joined(separator: "\n")
    private let envelope = RequestEnvelope(system: "sys", tools: [ToolSpec(name: "shell", description: "跑", parameters: [])])

    private static func text(_ n: Int, _ count: Int = 1_000) -> String { "第\(n)条" + String(repeating: "字", count: count) }

    /// 十条各约一千 token 的用户话:窗口 10000 时超过触发线(8000),保留尾部 1600 → 切在第 8 条之后。
    private func tenLongUsers() -> Conversation {
        Conversation(items: (1...10).map { .user(Self.text($0)) })
    }

    private func compactor(_ model: DraftModel, window: Int = 10_000) -> SummaryCompaction {
        SummaryCompaction(slimming: ToolResultSlimming(budget: ContextBudget(windowTokens: window)), model: model, modelName: "cheap")
    }

    @Test("没到触发线:不调模型,原样交回")
    func belowTriggerUntouched() async {
        let model = DraftModel([.success(Self.goodDraft)])
        let ledger = Conversation(items: [.user("短")])
        #expect(await compactor(model).compact(ledger, envelope: envelope) == ledger)
        #expect(model.requests.isEmpty)
    }

    @Test("瘦身就降到触发线以下:不调模型")
    func slimmingSufficesNoSummary() async {
        let model = DraftModel([.success(Self.goodDraft)])
        let big = String(repeating: "x", count: 30_000)
        let ledger = Conversation(items: [
            .user("看"), .assistant(AssistantMessage(text: "", calls: [ToolCall(id: "c", name: "shell", args: [:])])),
            .toolResult(callID: "c", name: "shell", result: .success(big)),
        ])
        let out = await compactor(model, window: 12_000).compact(ledger, envelope: envelope)
        #expect(model.requests.isEmpty)
        #expect(out.entries.count == ledger.entries.count + 1)  // 只多一条瘦身短版
    }

    @Test("瘦完仍超线:账尾按序追加四条,检查点盖住保留尾部之前的全部,尾部原样")
    func appendsFourRecordsInOrder() async throws {
        let model = DraftModel([.success(Self.goodDraft)])
        let ledger = tenLongUsers()
        let out = await compactor(model).compact(ledger, envelope: envelope)
        let added = Array(out.entries.dropFirst(ledger.entries.count))
        #expect(added.count == 4)
        guard added.count == 4, case .compactionStart(let start) = added[0].kind, case .compactionSummary(let summary) = added[1].kind,
              case .item(.user(let checkpoint), .replace(1, 8, 1, let summarySeq)) = added[2].kind,
              case .compactionEnd(let end) = added[3].kind else {
            Issue.record("四条的形状不对:\(added.map(\.kind))"); return
        }
        #expect(start.reason == .stepBoundary)
        #expect(summary.covered == Array(1...8) && summary.model == "cheap" && summary.draft == Self.goodDraft)
        #expect((summary.tokensBefore ?? 0) > 7_000)
        #expect(summarySeq == added[1].seq)
        #expect(checkpoint == CheckpointTemplate.render(Self.goodDraft))
        #expect(end.failure == nil)
        #expect(out.compactedForModel() == [.user(checkpoint), .user(Self.text(9)), .user(Self.text(10))])
        #expect(out.items == ledger.items)  // 原样投影一条不少
        #expect(out.foldIssues.isEmpty)
        // 摘要请求:系统提示词 + 工具定义 + 被压那段 + 整理指令,不带状态块
        let request = try #require(model.requests.first)
        #expect(request.system == "sys" && request.tools == envelope.tools && request.runtimeContext == nil)
        #expect(request.items == (1...8).map { .user(Self.text($0)) } + [.user(CheckpointTemplate.instruction)])
    }

    @Test("切点不拆工具调用与它的结果:落在结果上就往前挪到调用之前")
    func cutKeepsCallResultPair() async throws {
        let model = DraftModel([.success(Self.goodDraft)])
        let call = ToolCall(id: "c1", name: "shell", args: [:])
        let ledger = Conversation(items: (1...7).map { .user(Self.text($0)) } + [
            .assistant(AssistantMessage(text: "", calls: [call])),
            .toolResult(callID: "c1", name: "shell", result: .success(Self.text(8))),
            .user(Self.text(9)),
        ])
        let out = await compactor(model).compact(ledger, envelope: envelope)
        let view = out.compactedForModel()
        #expect(view.count == 4)
        #expect(view.dropFirst().first == .assistant(AssistantMessage(text: "", calls: [call])))
    }

    @Test("账上已有旧检查点:再压时它在被压那段里,整理指令要求并进新的")
    func mergesOldCheckpoint() async throws {
        let model = DraftModel([.success(Self.goodDraft)])
        let compaction = compactor(model)
        let first = await compaction.compact(tenLongUsers(), envelope: envelope)
        let grown = (11...20).reduce(first) { $0.appending(.user(Self.text($1))) }
        let second = await compaction.compact(grown, envelope: envelope)
        let request = try #require(model.requests.last)
        #expect(request.items.first == .user(CheckpointTemplate.render(Self.goodDraft)))
        #expect(CheckpointTemplate.instruction.contains("并进新的检查点"))
        #expect(second.compactedForModel().first == .user(CheckpointTemplate.render(Self.goodDraft)))
        #expect(second.compactedForModel().count == 3)
        #expect(second.foldIssues.isEmpty)
    }

    @Test("第一次失败、重试成功:只记一次成功的四条")
    func retrySucceeds() async {
        let model = DraftModel([.failure(Boom()), .success(Self.goodDraft)])
        let ledger = tenLongUsers()
        let out = await compactor(model).compact(ledger, envelope: envelope)
        #expect(model.requests.count == 2)
        #expect(out.entries.count == ledger.entries.count + 4)
    }

    @Test("失败两次(出错 / 空 / 八段不全 / 不比原文小):带着完整历史继续,账上只记开始与带原因的结束")
    func failsTwiceThenDegrades() async throws {
        let huge = Self.goodDraft + String(repeating: "长", count: 20_000)
        for (script, why) in [([Result<String, Error>.failure(Boom())], "出错"), ([.success("  ")], "输出为空"),
                              ([.success("## 1. 用户的请求与意图\n只有一段")], "八段不全"), ([.success(huge)], "不比被压的原文小")] {
            let model = DraftModel(script)
            let ledger = tenLongUsers()
            let out = await compactor(model).compact(ledger, envelope: envelope)
            #expect(model.requests.count == 2, "\(why)")
            let added = Array(out.entries.dropFirst(ledger.entries.count))
            guard added.count == 2, case .compactionStart = added[0].kind, case .compactionEnd(let end) = added[1].kind else {
                Issue.record("\(why):\(added.map(\.kind))"); continue
            }
            #expect(end.failure?.contains(why) == true, "\(String(describing: end.failure))")
            #expect(out.compactedForModel() == ledger.compactedForModel())
        }
    }

    @Test("摘要请求自身报上下文超长:重试只压前一半")
    func summaryOverflowRetriesHalf() async throws {
        let model = DraftModel([.failure(ContextWindowExceeded(detail: "too long")), .success(Self.goodDraft)])
        let ledger = tenLongUsers()
        let out = await compactor(model).compact(ledger, envelope: envelope)
        #expect(model.requests.map(\.items.count) == [9, 5])  // 8 条 + 指令 → 4 条 + 指令
        #expect(out.compactedForModel().count == 1 + 6)
    }

    @Test("接口报上下文超长:没到触发线也做摘要")
    func overflowForcesSummary() async {
        let model = DraftModel([.success(Self.goodDraft)])
        let ledger = Conversation(items: (1...4).map { .user(Self.text($0, 300)) })
        let out = await compactor(model, window: 1_000).compact(ledger, envelope: envelope, reason: .contextOverflow)
        #expect(model.requests.count == 1)
        guard case .compactionStart(let start) = out.entries[ledger.entries.count].kind else { Issue.record("没有压缩开始"); return }
        #expect(start.reason == .contextOverflow)
    }

    @Test("摘要请求被取消:什么也不记,账原样交回")
    func cancelledLeavesLedger() async {
        let model = DraftModel([.failure(CancellationError())])
        let ledger = tenLongUsers()
        #expect(await compactor(model).compact(ledger, envelope: envelope) == ledger)
    }

    // MARK: - 接进循环

    /// 决策模型:前几步各调一次工具,最后收口;记下每次请求。
    final class StepModel: LanguageModel, @unchecked Sendable {
        private let lock = NSLock()
        private var step = 0
        private let toolSteps: Int
        private var seen: [ModelRequest] = []
        private let timeline: Timeline?
        init(toolSteps: Int, timeline: Timeline? = nil) {
            self.toolSteps = toolSteps
            self.timeline = timeline
        }
        func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, Error> {
            timeline?.note("decide")
            let reply: AssistantMessage = lock.withLock {
                seen.append(request)
                step += 1
                return step <= toolSteps
                    ? AssistantMessage(text: "", calls: [ToolCall(id: "c\(step)", name: "shell", args: [:])])
                    : AssistantMessage(text: "完成")
            }
            return AsyncThrowingStream { $0.yield(.done(reply)); $0.finish() }
        }
        var requests: [ModelRequest] { lock.withLock { seen } }
    }

    struct WordyTools: ToolExecuting {
        var specs: [ToolSpec] { [ToolSpec(name: "shell", description: "跑", parameters: [])] }
        func execute(_ call: ToolCall) async throws -> ToolResult { .success(String(repeating: "果", count: 1_500)) }
    }

    struct Quiet: Sensing {
        func observe() async -> Observation { Observation(text: "屏幕") }
    }

    @Test("接进循环:摘要请求与上一次决策请求前缀逐字相同;按账复原的每次决策请求与当时发出的逐字相同;压缩后重记请求配置")
    func wiredIntoLoop() async throws {
        let timeline = Timeline()
        let decide = StepModel(toolSteps: 4, timeline: timeline)
        let summarize = DraftModel([.success(Self.goodDraft)], timeline: timeline)
        let compaction = SummaryCompaction(slimming: ToolResultSlimming(budget: ContextBudget(windowTokens: 6_000)), model: summarize)
        let loop = AgentLoop(model: decide, tools: WordyTools(), sensors: Quiet(), system: "sys",
                             compactor: compaction, modelName: "glm")
        let outcome = try await loop.run(Conversation(items: [.user("用户说:「干活」")]))
        let ledger = outcome.conversation
        #expect(outcome.finalText == "完成")
        let summaryRequest = try #require(summarize.requests.first)
        // 摘要请求与它之前的最后一次决策请求比:系统提示词、工具定义相同,被压那段是那次请求条目的前缀(命中前缀缓存)。
        // 注:这一步若先瘦过身(短版换掉了某条工具结果),前缀在那条处就不同了,这一次不命中缓存——本测试的工具结果不到瘦身阈值
        let decidesBefore = try #require(timeline.all.firstIndex(of: "summary"))
        #expect(decidesBefore >= 1)
        let previous = decide.requests[decidesBefore - 1]
        #expect(previous.system == summaryRequest.system && previous.tools == summaryRequest.tools)
        #expect(previous.items.starts(with: summaryRequest.items.dropLast()))
        // 每条带请求戳的回复都能从账上逐字复原
        let replies = ledger.entries.filter { $0.requestStamp != nil }
        #expect(replies.count == decide.requests.count)
        for (reply, sent) in zip(replies, decide.requests) {
            #expect(try ledger.restoredRequest(forReplySeq: reply.seq) == sent)
        }
        // 四条连号;压缩之后的第一次请求引用的是压缩之后重记的那条配置
        let startIndex = try #require(ledger.entries.firstIndex { if case .compactionStart = $0.kind { return true } else { return false } })
        let four = ledger.entries[startIndex..<(startIndex + 4)].map(\.seq)
        #expect(four == Array(four[0]...(four[0] + 3)))
        let requestsAfter = ledger.entries[(startIndex + 4)...].filter { if case .request = $0.kind { return true } else { return false } }
        #expect(!requestsAfter.isEmpty)
        let firstReplyAfter = try #require(ledger.entries[(startIndex + 4)...].first { $0.requestStamp != nil })
        #expect(firstReplyAfter.requestStamp?.requestSeq == requestsAfter.first?.seq)
        #expect(ledger.foldIssues.isEmpty)
    }

    @Test("接口报超长、摘要也失败:模型视图没变就不白发,按模型出错收尾;账上留着失败警告")
    func overflowWithoutGainDoesNotResend() async throws {
        let decide = OverflowModel()
        let summarize = DraftModel([.failure(Boom())])
        let compaction = SummaryCompaction(slimming: ToolResultSlimming(budget: ContextBudget(windowTokens: 6_000)), model: summarize)
        let loop = AgentLoop(model: decide, tools: WordyTools(), sensors: Quiet(), system: "sys", compactor: compaction)
        let ledger = Conversation(items: (1...4).map { .user(Self.text($0, 600)) })
        do {
            _ = try await loop.run(ledger)
            Issue.record("应当按模型出错收尾")
        } catch let aborted as LoopAborted {
            #expect(aborted.reason == LoopAborted.modelErrorReason)
            #expect(decide.calls == 1)
            #expect(aborted.conversation.entries.contains { if case .compactionEnd(let end) = $0.kind { return end.failure != nil } else { return false } })
        }
    }

    /// 每次都报上下文超长,记下被调了几次。
    final class OverflowModel: LanguageModel, @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, Error> {
            lock.withLock { count += 1 }
            return AsyncThrowingStream { $0.finish(throwing: ContextWindowExceeded(detail: "too long")) }
        }
        var calls: Int { lock.withLock { count } }
    }

    @Test("请求配置按记录文件段记:同一次运行的几轮只记一条;新的一次运行、压缩成功之后各重记")
    func requestConfigPerSegment() async throws {
        func run(_ ledger: Conversation, runFirstSeq: Int) async throws -> Conversation {
            let loop = AgentLoop(model: StepModel(toolSteps: 0), tools: WordyTools(), sensors: Quiet(), system: "sys",
                                 runFirstSeq: runFirstSeq)
            return try await loop.run(ledger).conversation
        }
        func requests(_ log: Conversation) -> Int {
            log.entries.filter { if case .request = $0.kind { return true } else { return false } }.count
        }
        let first = try await run(Conversation(items: [.user("一")]), runFirstSeq: 1)
        let sameRun = try await run(first.appending(.user("二")), runFirstSeq: 1)
        #expect(requests(sameRun) == 1)
        let nextRun = sameRun.appending(.user("三"))
        let next = try await run(nextRun, runFirstSeq: nextRun.nextSeq - 1)
        #expect(requests(next) == 2)
    }

    @Test("请求戳落盘:发出序号压成区间串,读回逐个相同;早先的整数数组也认")
    func stampRangeEncoding() throws {
        let stamp = RequestStamp(requestSeq: 3, sentSeqs: [9, 1, 2, 3, 5, 7, 8], runtimeContext: nil)
        let data = try JSONEncoder().encode(stamp)
        #expect(String(decoding: data, as: UTF8.self).contains(#""sentSeqs":"9,1-3,5,7-8""#))
        #expect(try JSONDecoder().decode(RequestStamp.self, from: data) == stamp)
        let legacy = Data(#"{"requestSeq":3,"sentSeqs":[1,2,4]}"#.utf8)
        #expect(try JSONDecoder().decode(RequestStamp.self, from: legacy).sentSeqs == [1, 2, 4])
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(RequestStamp.self, from: Data(#"{"requestSeq":3,"sentSeqs":"5-2"}"#.utf8)) }
        #expect(RequestStamp.compress([]) == "" && RequestStamp.expand("") == [])
        // 坏数据撑不爆内存:展开超过上限的区间串当坏行
        #expect(RequestStamp.expand("1-9999999999") == nil)
        #expect(RequestStamp.expand("1-\(RequestStamp.maxExpandedCount)") == [Int](1...RequestStamp.maxExpandedCount))
        #expect(RequestStamp.expand("0,1-\(RequestStamp.maxExpandedCount)") == nil)
    }

    @Test("八段标题宽容比对:序号、#、*、冒号、中文序号都认;只在正文里提到不算")
    func tolerantHeadings() {
        let loose = CheckpointTemplate.sections.enumerated().map { "**\($0.offset + 1)、\($0.element):**\n无" }.joined(separator: "\n")
        #expect(CheckpointTemplate.hasAllSections(loose))
        let chinese = CheckpointTemplate.sections.map { "### 一、 \($0)\n无" }.joined(separator: "\n")
        #expect(CheckpointTemplate.hasAllSections(chinese))
        let inline = "## 1. 用户的请求与意图\n正文提到关键概念、文件与代码、错误与修复、未完成的事、当前工作、下一步、关键背景"
        #expect(!CheckpointTemplate.hasAllSections(inline))
        // 标题后紧跟正文或分隔符的写法:各自单认,也能凑齐八段
        let accepted = ["## 7. 下一步:无", "### 4. 错误与修复 —— 无", "**用户的请求与意图**:见下", "## 2. 关键概念 / Key concepts",
                        "- 文件与代码(无)", "5、未完成的事:无", "六、当前工作", "## 8. 关键背景"]
        for (line, title) in zip(accepted, ["下一步", "错误与修复", "用户的请求与意图", "关键概念",
                                            "文件与代码", "未完成的事", "当前工作", "关键背景"]) {
            #expect(CheckpointTemplate.isHeading(Substring(line), title), "\(line)")
        }
        #expect(CheckpointTemplate.hasAllSections(accepted.joined(separator: "\n")))
        // 标题只是更长的词的开头、或出现在句中:不认
        #expect(!CheckpointTemplate.isHeading("## 下一步计划", "下一步"))
        #expect(!CheckpointTemplate.isHeading("接下来是下一步:无", "下一步"))
    }

    @Test("摘要请求一直超长:对半再对半,直到半段为空判失败,不发空请求")
    func overflowHalvesUntilEmpty() async throws {
        let model = DraftModel([.failure(ContextWindowExceeded(detail: "too long"))])
        let ledger = tenLongUsers()
        let out = await compactor(model).compact(ledger, envelope: envelope)
        #expect(model.requests.map(\.items.count) == [9, 5, 3, 2])
        guard case .compactionEnd(let end) = out.entries.last?.kind else { Issue.record("没有失败警告"); return }
        #expect(end.failure?.contains("对半到空") == true)
    }

    @Test("摘要请求超长两次后放得下:取放得下的那一半")
    func overflowHalvesTwice() async throws {
        let overflow = Result<String, Error>.failure(ContextWindowExceeded(detail: "too long"))
        let model = DraftModel([overflow, overflow, .success(Self.goodDraft)])
        let out = await compactor(model).compact(tenLongUsers(), envelope: envelope)
        #expect(model.requests.map(\.items.count) == [9, 5, 3])
        #expect(out.compactedForModel().count == 1 + 8)
    }

    @Test("失败退避:这次运行里账没再长够触发线的 10% 就不再调模型;长够了、或换了一次运行,再试")
    func backoffAfterFailure() async throws {
        let model = DraftModel([.success("")])
        let compaction = compactor(model)
        let failed = await compaction.compact(tenLongUsers(), envelope: envelope)
        #expect(model.requests.count == 2)
        let small = failed.appending(.user(Self.text(11, 100)))
        _ = await compaction.compact(small, envelope: envelope)
        _ = await compaction.compact(small, envelope: envelope, reason: .contextOverflow)
        #expect(model.requests.count == 2)
        let grown = failed.appending(.user(Self.text(11, 900)))
        _ = await compaction.compact(grown, envelope: envelope)
        #expect(model.requests.count == 4)
        let nextRun = RequestEnvelope(system: envelope.system, tools: envelope.tools, runFirstSeq: small.nextSeq - 1)
        _ = await compaction.compact(small, envelope: nextRun)
        #expect(model.requests.count == 6)
    }

    @Test("例行那次是请求出错:紧接着的超长强制压缩放行一次;那次也失败,再来的照常退避")
    func overflowRetriesOnceAfterRequestError() async throws {
        let model = DraftModel([.failure(Boom())])
        let compaction = compactor(model)
        let failed = await compaction.compact(tenLongUsers(), envelope: envelope)
        #expect(model.requests.count == 2)
        let forced = await compaction.compact(failed, envelope: envelope, reason: .contextOverflow)
        #expect(model.requests.count == 4)
        _ = await compaction.compact(forced, envelope: envelope, reason: .contextOverflow)
        #expect(model.requests.count == 4)
        // 例行那次是内容问题(输出为空):超长强制压缩照常退避
        let empty = DraftModel([.success("")])
        let emptyFailed = await compactor(empty).compact(tenLongUsers(), envelope: envelope)
        _ = await compactor(empty).compact(emptyFailed, envelope: envelope, reason: .contextOverflow)
        #expect(empty.requests.count == 2)
    }
}
