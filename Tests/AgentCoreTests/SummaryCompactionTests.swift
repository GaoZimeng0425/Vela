import Foundation
import SessionCore
import Testing
@testable import AgentCore

/// 摘要压缩(ADR-0024 4.8 第 4–7 条):瘦身之后仍超线才做;四条按序;保留尾部、不拆调用与结果;
/// 失败重试一次再降级;摘要请求与上一次请求前缀逐字相同;按日志复原的历史请求与当时发出的逐字相同。
/// 压缩只在会话日志上追加事件(ADR-0033 第 11.3 节):`compaction/start` → `compaction/summary` → 检查点(一条 user 消息,
/// surface 替换盖住被压的那一段)→ `compaction/end`。
@Suite("摘要压缩", .timeLimit(.minutes(1)))
struct SummaryCompactionTests {
    // AgentCore 与 SessionCore 都有 `AssistantMessage`、`TokenUsage`:这里说的是 provider 层那一对(AgentCore 的)
    typealias AssistantMessage = AgentCore.AssistantMessage
    typealias TokenUsage = AgentCore.TokenUsage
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
    private func tenLongUsers() throws -> SessionLog {
        try seededSession(users(1...10))
    }

    private func users(_ n: ClosedRange<Int>) -> [ConversationItem] { n.map { .user(Self.text($0)) } }

    private func compactor(_ model: DraftModel, window: Int = 10_000, openingKept: Int = 0) -> SummaryCompaction {
        SummaryCompaction(slimming: ToolResultSlimming(budget: ContextBudget(windowTokens: window)), model: model, modelName: "cheap",
                          openingKept: openingKept)
    }

    private func compact(_ compaction: SummaryCompaction, _ session: SessionLog, reason: CompactionReason = .stepBoundary,
                         envelope: RequestEnvelope? = nil) async -> Bool {
        await compaction.compact(session, turn: 1, envelope: envelope ?? self.envelope, reason: reason)
    }

    /// 压缩追加的事件(跳过种下的历史)
    private func added(_ session: SessionLog, after seeded: Int) -> [SessionEvent] { Array(session.events.dropFirst(seeded)) }

    private func checkpoint() -> String { CheckpointTemplate.render(Self.goodDraft) }

    /// 照一份事件日志原样重建一场会话(同一份日志的副本,接着往下记;重启读回也是这个形状)
    private func replayed(_ events: [SessionEvent]) throws -> SessionLog {
        try SessionLog(id: "replayed-\(UUID().uuidString.prefix(8))", seed: events)
    }

    @Test("没到触发线:不调模型,什么都不追加")
    func belowTriggerUntouched() async throws {
        let model = DraftModel([.success(Self.goodDraft)])
        let session = try seededSession([.user("短")])
        #expect(await compact(compactor(model), session) == false)
        #expect(model.requests.isEmpty)
        #expect(session.events(of: "compaction/start").isEmpty)
    }

    @Test("瘦身就降到触发线以下:不调模型")
    func slimmingSufficesNoSummary() async throws {
        let model = DraftModel([.success(Self.goodDraft)])
        let big = String(repeating: "x", count: 30_000)
        let session = try seededSession([
            .user("看"), .assistant(AssistantMessage(text: "", calls: [ToolCall(id: "c", name: "shell", args: [:])])),
            .toolResult(callID: "c", name: "shell", result: .success(big)),
        ])
        let seeded = session.events.count
        #expect(await compact(compactor(model, window: 12_000), session))
        #expect(model.requests.isEmpty)
        #expect(session.events.count == seeded + 1) // 只多一条瘦身短版
    }

    @Test("瘦完仍超线:日志尾按序追加四条,检查点盖住保留尾部之前的全部,尾部原样")
    func appendsFourRecordsInOrder() async throws {
        let model = DraftModel([.success(Self.goodDraft)])
        let session = try tenLongUsers()
        #expect(await compact(compactor(model), session))
        let added = added(session, after: 10)
        #expect(added.map(\.type) == ["compaction/start", "compaction/summary", "user/message", "compaction/end"])
        guard added.count == 4, case .compactionStart(let start) = added[0].data, case .compactionSummary(let summary) = added[1].data,
              case .userMessage(let message) = added[2].data, case .compactionEnd(let end) = added[3].data else {
            Issue.record("四条的形状不对:\(added.map(\.type))")
            return
        }
        #expect(start.turn == 1)
        #expect(summary.compactionId == start.compactionId && end.compactionId == start.compactionId)
        let eight = try (0..<8).map { try SessionSeq($0) }
        #expect(summary.shadowedSeqs == eight)
        #expect(summary.shadowedRange == ShadowedRange(start: eight[0], end: eight[7]))
        #expect(summary.model == "cheap" && summary.provider == "vela")
        #expect(summary.shadowedTokenCount > 7_000)
        #expect(SessionRequestAssembly.text(of: summary.summary) == checkpoint())
        #expect(SessionRequestAssembly.text(of: summary.rawOutput ?? []) == Self.goodDraft)
        #expect(summary.llmStreamCall == true)
        #expect(added[2].surfaceOp == .replace(startSeq: eight[0], endSeq: eight[7]))
        #expect(added[2].sourceEventSeqs == [added[0].seq, added[1].seq] + eight)
        #expect(SessionRequestAssembly.text(of: message.content) == checkpoint())
        #expect(end.error == nil)
        #expect(session.modelItems == [.user(checkpoint())] + users(9...10))
        #expect(session.loggedItems == users(1...10) + [.user(checkpoint())]) // 被压的仍在日志里
        // 摘要请求:系统提示词 + 工具定义 + 被压那段 + 整理指令,不带状态块
        let request = try #require(model.requests.first)
        #expect(request.system == "sys" && request.tools == envelope.tools && request.runtimeContext == nil)
        #expect(request.items == users(1...8) + [.user(CheckpointTemplate.instruction)])
    }

    @Test("面上被换下的旧观察也一起盖掉:被压的那一段按面上的位置算全")
    func shadowsOldObservationsInTheRegion() async throws {
        let model = DraftModel([.success(Self.goodDraft)])
        // 十条长话,其中夹着三份观察(只有最后一份进模型历史)
        var items: [ConversationItem] = []
        for n in 1...10 {
            items.append(.user(Self.text(n)))
            if n == 2 || n == 5 || n == 9 { items.append(.observation(Observation(text: "屏\(n)"))) }
        }
        let session = try seededSession(items)
        #expect(session.modelItems.filter { $0.isObservation }.map { if case .observation(let o) = $0 { return o.text } else { return "" } }
            == ["屏9"])
        #expect(await compact(compactor(model), session))
        guard case .compactionSummary(let summary)? = session.events(of: "compaction/summary").first?.data else {
            Issue.record("没有摘要")
            return
        }
        // 检查点盖住第 1 到第 8 条长话,中间的两份旧观察(第 2、5 条之后)也在被盖的节点里
        let nodes = try session.surface().nodes
        #expect(nodes.count == 4) // 检查点、第 9 条、观察、第 10 条
        #expect(summary.shadowedSeqs.count == 8 + 2)
        #expect(session.events(of: "vela/observation").count == 3) // 观察记录一条不少
    }

    @Test("切点不拆工具调用与它的结果:落在结果上就往前挪到调用之前")
    func cutKeepsCallResultPair() async throws {
        let model = DraftModel([.success(Self.goodDraft)])
        let call = ToolCall(id: "c1", name: "shell", args: [:])
        let session = try seededSession(users(1...7) + [
            .assistant(AssistantMessage(text: "", calls: [call])),
            .toolResult(callID: "c1", name: "shell", result: .success(Self.text(8))),
            .user(Self.text(9)),
        ])
        _ = await compact(compactor(model), session)
        let view = session.modelItems
        #expect(view.count == 4)
        #expect(view.dropFirst().first == .assistant(AssistantMessage(text: "", calls: [call])))
    }

    @Test("日志里已有旧检查点:再压时它在被压那段里,整理指令要求并进新的")
    func mergesOldCheckpoint() async throws {
        let model = DraftModel([.success(Self.goodDraft)])
        let compaction = compactor(model)
        let session = try tenLongUsers()
        _ = await compact(compaction, session)
        try session.seed(users(11...20))
        _ = await compact(compaction, session)
        let request = try #require(model.requests.last)
        #expect(request.items.first == .user(checkpoint()))
        #expect(CheckpointTemplate.instruction.contains("并进新的检查点"))
        #expect(session.modelItems.first == .user(checkpoint()))
        #expect(session.modelItems.count == 3)
    }

    @Test("留开场:盖住的不含第一条、摘要请求里带着它;第二次压缩后仍是开场加一条检查点")
    func keepsOpening() async throws {
        let model = DraftModel([.success(Self.goodDraft)])
        let compaction = compactor(model, openingKept: 1)
        let session = try tenLongUsers()
        #expect(await compact(compaction, session))
        let summary = try #require(session.events(of: "compaction/summary").first)
        guard case .compactionSummary(let data) = summary.data else { return }
        #expect(data.shadowedSeqs == (try (1..<8).map { try SessionSeq($0) }))
        #expect(data.shadowedTokenCount == users(2...8).reduce(0) { $0 + compaction.slimming.estimator.tokens(of: $1) })
        #expect(model.requests.first?.items == users(1...8) + [.user(CheckpointTemplate.instruction)])
        #expect(session.modelItems == users(1...1) + [.user(checkpoint())] + users(9...10))
        try session.seed(users(11...20))
        #expect(await compact(compaction, session))
        #expect(Array(model.requests.last?.items.prefix(2) ?? []) == users(1...1) + [.user(checkpoint())])
        #expect(session.modelItems == users(1...1) + [.user(checkpoint())] + users(19...20))
    }

    @Test("留开场:检查点只和被盖住的部分比大小,开场再长也不算进去")
    func openingNotCountedAsOriginal() async throws {
        let model = DraftModel([.success(Self.goodDraft)])
        let session = try seededSession([.user(Self.text(1, 9_000)), .user("短"), .user(Self.text(3, 2_000))])
        _ = await compact(compactor(model, openingKept: 1), session)
        #expect(session.events(of: "compaction/summary").isEmpty)
        guard case .compactionEnd(let end)? = session.events(of: "compaction/end").last?.data else { Issue.record("没有失败警告"); return }
        #expect(end.error?.contains("不比被压的原文小") == true)
    }

    @Test("留开场时超长对半:对半的是被盖住的部分,退到开场以内就停,开场始终不被盖")
    func overflowKeepsOpening() async throws {
        let overflow = Result<String, Error>.failure(ContextWindowExceeded(detail: "too long"))
        let always = DraftModel([overflow])
        _ = await compact(compactor(always, openingKept: 1), try tenLongUsers())
        #expect(always.requests.map(\.items.count) == [9, 5, 3])
        let model = DraftModel([overflow, .success(Self.goodDraft)])
        let session = try tenLongUsers()
        _ = await compact(compactor(model, openingKept: 1), session)
        #expect(model.requests.map(\.items.count) == [9, 5])
        #expect(session.modelItems == users(1...1) + [.user(checkpoint())] + users(5...10))
    }

    @Test("第一次失败、重试成功:只记一次成功的四条")
    func retrySucceeds() async throws {
        let model = DraftModel([.failure(Boom()), .success(Self.goodDraft)])
        let session = try tenLongUsers()
        #expect(await compact(compactor(model), session))
        #expect(model.requests.count == 2)
        #expect(session.events.count == 10 + 4)
    }

    @Test("失败两次(出错 / 空 / 八段不全 / 不比原文小):带着完整历史继续,日志里只记开始与带原因的结束")
    func failsTwiceThenDegrades() async throws {
        let huge = Self.goodDraft + String(repeating: "长", count: 20_000)
        for (script, why) in [([Result<String, Error>.failure(Boom())], "出错"), ([.success("  ")], "输出为空"),
                              ([.success("## 1. 用户的请求与意图\n只有一段")], "八段不全"), ([.success(huge)], "不比被压的原文小")] {
            let model = DraftModel(script)
            let session = try tenLongUsers()
            _ = await compact(compactor(model), session)
            #expect(model.requests.count == 2, "\(why)")
            let added = added(session, after: 10)
            guard added.count == 2, case .compactionStart = added[0].data, case .compactionEnd(let end) = added[1].data else {
                Issue.record("\(why):\(added.map(\.type))")
                continue
            }
            #expect(end.error?.contains(why) == true, "\(String(describing: end.error))")
            #expect(session.modelItems == users(1...10))
        }
    }

    @Test("摘要请求自身报上下文超长:重试只压前一半")
    func summaryOverflowRetriesHalf() async throws {
        let model = DraftModel([.failure(ContextWindowExceeded(detail: "too long")), .success(Self.goodDraft)])
        let session = try tenLongUsers()
        _ = await compact(compactor(model), session)
        #expect(model.requests.map(\.items.count) == [9, 5]) // 8 条 + 指令 → 4 条 + 指令
        #expect(session.modelItems.count == 1 + 6)
    }

    @Test("接口报上下文超长:没到触发线也做摘要")
    func overflowForcesSummary() async throws {
        let model = DraftModel([.success(Self.goodDraft)])
        let session = try seededSession((1...4).map { .user(Self.text($0, 300)) })
        _ = await compact(compactor(model, window: 1_000), session, reason: .contextOverflow)
        #expect(model.requests.count == 1)
        #expect(session.events(of: "compaction/start").count == 1)
    }

    @Test("摘要请求被取消:历史原样;开始记录留在日志里(没有结束,与压到一半崩溃同形),不算一次失败")
    func cancelledLeavesHistory() async throws {
        let model = DraftModel([.failure(CancellationError())])
        let session = try tenLongUsers()
        #expect(await compact(compactor(model), session) == false)
        #expect(session.events(of: "compaction/start").count == 1)
        #expect(session.events(of: "compaction/end").isEmpty)
        #expect(session.modelItems == users(1...10))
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

    @Test("接进循环:摘要请求与上一次决策请求前缀逐字相同;按日志复原的每次决策请求与当时发出的逐字相同;压缩后重记请求头")
    func wiredIntoLoop() async throws {
        let timeline = Timeline()
        let decide = StepModel(toolSteps: 4, timeline: timeline)
        let summarize = DraftModel([.success(Self.goodDraft)], timeline: timeline)
        let compaction = SummaryCompaction(slimming: ToolResultSlimming(budget: ContextBudget(windowTokens: 6_000)), model: summarize)
        let loop = AgentLoop(model: decide, tools: WordyTools(), sensors: Quiet(), system: "sys",
                             compactor: compaction, modelName: "glm")
        let session = try makeSession()
        let outcome = try await loop.run(session, opening: [OpeningInput(id: nil, text: "用户说:「干活」")])
        #expect(outcome.finalText == "完成")
        let summaryRequest = try #require(summarize.requests.first)
        // 摘要请求与它之前的最后一次决策请求比:系统提示词、工具定义相同,被压那段是那次请求条目的前缀(命中前缀缓存)。
        // 注:这一步若先瘦过身(短版换掉了某条工具结果),前缀在那条处就不同了,这一次不命中缓存——本测试的工具结果不到瘦身阈值
        let decidesBefore = try #require(timeline.all.firstIndex(of: "summary"))
        #expect(decidesBefore >= 1)
        let previous = decide.requests[decidesBefore - 1]
        #expect(previous.system == summaryRequest.system && previous.tools == summaryRequest.tools)
        #expect(previous.items.starts(with: summaryRequest.items.dropLast()))
        // 每条有回复的请求都能从日志上逐字复原
        #expect(try restoredRequests(session) == decide.requests)
        // 四条连号;压缩之后的第一次请求带着压缩之后重记的那条请求头(开启一条新的模型消息序列)
        let events = session.events
        let startIndex = try #require(events.firstIndex { $0.type == "compaction/start" })
        #expect(events[startIndex..<(startIndex + 4)].map(\.type) == ["compaction/start", "compaction/summary", "user/message", "compaction/end"])
        let after = events[(startIndex + 4)...]
        guard let header = after.first(where: { $0.type == "request/header" }), case .requestHeader(let data) = header.data else {
            Issue.record("压缩之后没有重记请求头")
            return
        }
        #expect(data.reason == .series)
        #expect(data.startsSeries == true)
        // 压缩成功之后的第一次请求排在它之后
        let firstReplyAfter = try #require(after.first(where: { $0.type == "assistant/message" }))
        #expect(header.seq < firstReplyAfter.seq)
    }

    @Test("接口报超长、摘要也失败:历史没变就不白发,按模型出错收尾;日志里留着失败警告")
    func overflowWithoutGainDoesNotResend() async throws {
        let decide = OverflowModel()
        let summarize = DraftModel([.failure(Boom())])
        let compaction = SummaryCompaction(slimming: ToolResultSlimming(budget: ContextBudget(windowTokens: 6_000)), model: summarize)
        let loop = AgentLoop(model: decide, tools: WordyTools(), sensors: Quiet(), system: "sys", compactor: compaction)
        let session = try seededSession((1...4).map { .user(Self.text($0, 600)) })
        do {
            _ = try await loop.run(session)
            Issue.record("应当按模型出错收尾")
        } catch let aborted as LoopAborted {
            #expect(aborted.reason == LoopAborted.modelErrorReason)
            #expect(decide.calls == 1)
            #expect(session.events(of: "compaction/end").contains { event in
                if case .compactionEnd(let end) = event.data { return end.error != nil }
                return false
            })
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

    @Test("请求头按变化记:同一场会话连着几轮、配置没变只记一条")
    func requestHeaderPerSession() async throws {
        let session = try makeSession()
        for text in ["一", "二"] {
            let loop = AgentLoop(model: StepModel(toolSteps: 0), tools: WordyTools(), sensors: Quiet(), system: "sys")
            _ = try await loop.run(session, opening: [OpeningInput(id: nil, text: text)])
        }
        #expect(session.events(of: "request/header").count == 1)
        #expect(session.events(of: "turn/start").count == 2)
        #expect(session.userTexts == ["一", "二"])
    }

    @Test("请求戳落盘(旧记录的读法):发出序号压成区间串,读回逐个相同;早先的整数数组也认")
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
        let session = try tenLongUsers()
        _ = await compact(compactor(model), session)
        #expect(model.requests.map(\.items.count) == [9, 5, 3, 2])
        guard case .compactionEnd(let end)? = session.events(of: "compaction/end").last?.data else { Issue.record("没有失败警告"); return }
        #expect(end.error?.contains("对半到空") == true)
    }

    @Test("摘要请求超长两次后放得下:取放得下的那一半")
    func overflowHalvesTwice() async throws {
        let overflow = Result<String, Error>.failure(ContextWindowExceeded(detail: "too long"))
        let model = DraftModel([overflow, overflow, .success(Self.goodDraft)])
        let session = try tenLongUsers()
        _ = await compact(compactor(model), session)
        #expect(model.requests.map(\.items.count) == [9, 5, 3])
        #expect(session.modelItems.count == 1 + 8)
    }

    @Test("失败退避:这次运行里日志没再长够触发线的 10% 就不再调模型;长够了、或换了一次运行,再试")
    func backoffAfterFailure() async throws {
        let model = DraftModel([.success("")])
        let compaction = compactor(model)
        let failed = try tenLongUsers()
        _ = await compact(compaction, failed)
        #expect(model.requests.count == 2)
        let failedEvents = failed.snapshotEvents()
        // 只长了一点点:例行、超长强制都退避
        try failed.seed([.user(Self.text(11, 100))])
        _ = await compact(compaction, failed)
        _ = await compact(compaction, failed, reason: .contextOverflow)
        #expect(model.requests.count == 2)
        // 长够了(从失败那一刻的日志另起一份副本再长):再试
        let grown = try replayed(failedEvents)
        try grown.seed([.user(Self.text(11, 900))])
        _ = await compact(compaction, grown)
        #expect(model.requests.count == 4)
        // 换了一次运行(上次失败在上次运行里):也再试。`runFirstSeq` 是这次运行开头那条事件的序号
        let nextRun = RequestEnvelope(system: envelope.system, tools: envelope.tools, runFirstSeq: failed.events.count - 1)
        _ = await compaction.compact(failed, turn: 2, envelope: nextRun, reason: .stepBoundary)
        #expect(model.requests.count == 6)
    }

    @Test("例行那次是请求出错:紧接着的超长强制压缩放行一次;那次也失败,再来的照常退避")
    func overflowRetriesOnceAfterRequestError() async throws {
        let model = DraftModel([.failure(Boom())])
        let compaction = compactor(model)
        let session = try tenLongUsers()
        _ = await compact(compaction, session)
        #expect(model.requests.count == 2)
        _ = await compact(compaction, session, reason: .contextOverflow)
        #expect(model.requests.count == 4)
        _ = await compact(compaction, session, reason: .contextOverflow)
        #expect(model.requests.count == 4)
        // 例行那次是内容问题(输出为空):超长强制压缩照常退避
        let empty = DraftModel([.success("")])
        let emptyFailed = try tenLongUsers()
        _ = await compact(compactor(empty), emptyFailed)
        _ = await compact(compactor(empty), emptyFailed, reason: .contextOverflow)
        #expect(empty.requests.count == 2)
    }
}
