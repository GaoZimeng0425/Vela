import AgentCore
import Foundation
import SessionCore
import Speaker
import StatusSurface
import Testing
import TestWaits
@testable import Session

/// 二·丙接线(ADR-0026 第 10 节):重试策略挂钩(4.1)、收尾一问(第 6 节)、截断与原地打转的结局映射(4.2、第 8 节)、
/// 一轮没回上的「未处理」标记(4.4)、标题栏用量(第 3 节)。循环的新行为(一步多调用、截断交付、用量挂账)已合进来,
/// 文件末尾那几条走真循环端到端;前面的用假模型按剧本走到能走到的位置,走不到的直接测结论类型。
/// ADR-0033 之后:重试行、会话结局由循环记进会话日志(`vela/retry`、`turn/end`),不再有 session-end 行;
/// 消息列表与标题栏从投影取数。
@MainActor
@Suite("二·丙接线", .timeLimit(.minutes(2)))
struct LoopWiringTests {
    // AgentCore 与 SessionCore 都有 `TokenUsage`、`AssistantMessage`:这里说的是 provider 层那一对(AgentCore 的)
    typealias TokenUsage = AgentCore.TokenUsage
    typealias AssistantMessage = AgentCore.AssistantMessage

    // MARK: - 假件

    /// 带分类的错(会话层不依赖 Provider,测试自带)
    struct CarriedFailure: Error, ModelFailureCarrying, CustomStringConvertible, LocalizedError {
        let failure: ModelFailure
        var modelFailure: ModelFailure { failure }
        // 真实的接口错误(`ModelError`)也是这样把自己的一句话放在 errorDescription 上,循环的重试记录取的是它
        var description: String { "服务器坏了(\(failure.kind))" }
        var errorDescription: String? { description }
    }

    /// 按剧本逐次回复(超出剧本重复最后一条);失败的一步抛带分类的错,挂住第几次请求等放开
    final class ScriptedModel: LanguageModel, @unchecked Sendable {
        enum Beat {
            case say(String)
            case call(String, [String: String] = [:], usage: TokenUsage? = nil)
            case fail(ModelFailure)
            /// 吐了一段字之后出错(值得重试的那类)
            case breakAfter(String, ModelFailure)
            /// 回复带用量(接口在最后一个数据块回报)
            case sayWithUsage(String, TokenUsage)
            /// 输出被截断:吐了一段字,结束原因是长度;`calls` 是回复里原本带着的调用
            case truncated(String, calls: [ToolCall] = [])
            /// 吐了一段字之后一直不说,直到被取消
            case hold(String)
        }

        private let lock = NSLock()
        private var beats: [Beat]
        private var seen: [ModelRequest] = []
        private var waiters: [(count: Int, continuation: CheckedContinuation<Void, Never>)] = []

        init(_ beats: [Beat]) { self.beats = beats }

        var requests: [ModelRequest] { lock.withLock { seen } }

        /// 等到模型被问过至少 `count` 次。最多等一小会儿:模型一直不被问时当场报红,而不是挂死
        func waitForRequests(_ count: Int, sourceLocation: SourceLocation = #_sourceLocation) async {
            _ = await TestWaits.bounded(sourceLocation: sourceLocation) { await self.waitUntilAsked(count) }
        }

        private func waitUntilAsked(_ count: Int) async {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let ready = lock.withLock { () -> Bool in
                    if seen.count >= count { return true }
                    waiters.append((count, continuation))
                    return false
                }
                if ready { continuation.resume() }
            }
        }

        func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, Error> {
            let (beat, reached): (Beat, [CheckedContinuation<Void, Never>]) = lock.withLock {
                seen.append(request)
                let reached = waiters.filter { $0.count <= seen.count }.map(\.continuation)
                waiters.removeAll { $0.count <= seen.count }
                let beat = beats.count > 1 ? beats.removeFirst() : beats[0]
                return (beat, reached)
            }
            reached.forEach { $0.resume() } // 锁外放开等「问到第几次」的
            return AsyncThrowingStream { continuation in
                switch beat {
                case .say(let text):
                    continuation.yield(.done(AssistantMessage(text: text)))
                    continuation.finish()
                case .call(let name, let args, let usage):
                    if let usage { continuation.yield(.usage(usage)) }
                    continuation.yield(.done(AssistantMessage(text: "", calls: [ToolCall(id: "c-\(name)", name: name,
                                                                                         arguments: .object(args.mapValues { .string($0) }))])))
                    continuation.finish()
                case .fail(let failure):
                    continuation.finish(throwing: CarriedFailure(failure: failure))
                case .breakAfter(let text, let failure):
                    continuation.yield(.textDelta(text))
                    continuation.finish(throwing: CarriedFailure(failure: failure))
                case .sayWithUsage(let text, let usage):
                    continuation.yield(.usage(usage))
                    continuation.yield(.done(AssistantMessage(text: text)))
                    continuation.finish()
                case .truncated(let text, let calls):
                    if !text.isEmpty { continuation.yield(.textDelta(text)) }
                    continuation.yield(.finished(.length))
                    continuation.yield(.done(AssistantMessage(text: text, calls: calls)))
                    continuation.finish()
                case .hold(let text):
                    let task = Task {
                        continuation.yield(.textDelta(text))
                        try? await Task.sleep(for: .seconds(60))
                        continuation.finish(throwing: CancellationError())
                    }
                    continuation.onTermination = { _ in task.cancel() }
                }
            }
        }
    }

    final class Panel: StatusPresenting {
        var gateChoices: GateChoices?
        var shown: [SessionPhase] = []
        func show(_ phase: SessionPhase) { shown.append(phase) }
    }

    final class Speech: SpeechSynthesizing, @unchecked Sendable {
        private let lock = NSLock()
        private var said: [String] = []
        func speak(_ text: String) async { lock.withLock { said.append(text) } }
        func stop() {}
        var spoken: [String] { lock.withLock { said } }
    }

    private let task = WorkerTask(taskID: "t-1", kind: "desktop", instruction: "整理桌面图片", triggerSeq: 7, rootSeq: 3)

    private func worker(_ model: ScriptedModel, approvals: TaskCardApprover = TaskCardApprover(),
                        sessions: AgentSessions = AgentSessions(), panel: Panel? = nil, maxSteps: Int = 30,
                        policy: RetryPolicy = RetryPolicy()) -> WorkerAgentRunner {
        WorkerAgentRunner(profile: .desktop, occupancy: ScreenOccupancy(), model: model, tools: FakeWorkerTools(), sensors: BlankScreenSensor(),
                          approvals: approvals, permissions: PermissionState(), frontmostBundleID: { nil },
                          landing: { $0 }, sessions: sessions, modelName: "m", maxSteps: maxSteps,
                          retryPolicy: policy, status: panel)
    }

    /// 落到临时目录的一套会话核心(读运行后的会话日志用)
    private func tempJournal() throws -> (sessions: AgentSessions, root: URL) {
        try tempSessions("wiring")
    }

    /// 一次运行日志里的重试记录(`vela/retry`,ADR-0033 第 11.3 节:循环自己记),按先后
    private func retries(_ sessions: AgentSessions, _ id: String?) async throws -> [(attempt: Int, delayMs: Int, error: String)] {
        guard let id else { return [] }
        return try await sessions.events(of: id).compactMap { event in
            guard case .plugin(let record) = event.data, record.type == VelaRecordType.retry.rawValue,
                  case .object(let fields) = record.data else { return nil }
            return (attempt: Int(fields["attempt"]?.doubleValue ?? -1),
                    delayMs: Int((fields["delayMs"]?.doubleValue ?? -1).rounded()),
                    error: fields["error"]?.stringValue ?? "")
        }
    }

    // MARK: - W1:重试策略(RetryPolicy)

    private static let retryable = CarriedFailure(failure: ModelFailure(kind: .server))

    @Test("退避:第 n 次重试等 0.5 × 2^(n-1),封顶 10 秒;随机源取中值时没有抖动")
    func backoffSchedule() {
        let policy = RetryPolicy()
        let neutral = { 0.5 }
        #expect(policy.plan(attempt: 1, error: Self.retryable, random: neutral).wait == .seconds(0.5))
        #expect(policy.plan(attempt: 2, error: Self.retryable, random: neutral).wait == .seconds(1))
        #expect(policy.plan(attempt: 4, error: Self.retryable, random: neutral).wait == .seconds(4))
        #expect(policy.plan(attempt: 5, error: Self.retryable, random: neutral).wait == .seconds(8))
        #expect(policy.plan(attempt: 6, error: Self.retryable, random: neutral).wait == .seconds(10))
        #expect(policy.plan(attempt: 10, error: Self.retryable, random: neutral).wait == .seconds(10))
    }

    @Test("抖动:±10%,下界与上界各对得上")
    func jitterBounds() {
        let policy = RetryPolicy()
        #expect(policy.plan(attempt: 1, error: Self.retryable, random: { 0 }).wait == .seconds(0.45))
        #expect(policy.plan(attempt: 1, error: Self.retryable, random: { 1 }).wait == .seconds(0.55))
        #expect(policy.plan(attempt: 4, error: Self.retryable, random: { 1 }).wait == .seconds(4.4))
    }

    @Test("最多 10 次:第 10 次失败还重试,第 11 次放弃")
    func retryCeiling() {
        let policy = RetryPolicy()
        #expect(policy.plan(attempt: 10, error: Self.retryable, random: { 0.5 }).wait != nil)
        let plan = policy.plan(attempt: 11, error: Self.retryable, random: { 0.5 })
        #expect(plan.wait == nil)
        #expect(plan.reason.contains("重试用尽"))
    }

    @Test("不值得重试的错直接放弃:其余 4xx、账户额度或套餐的问题、取消、上下文超长")
    func notRetryableKinds() {
        let policy = RetryPolicy()
        let rejected = CarriedFailure(failure: ModelFailure(kind: .rejected))
        #expect(policy.plan(attempt: 1, error: rejected).wait == nil)
        // 用量到顶、欠费这类(429 里单归一路):当场放弃,原因写明是账户或套餐的问题,不写「请求被拒」
        let quota = CarriedFailure(failure: ModelFailure(kind: .quota))
        #expect(policy.plan(attempt: 1, error: quota).wait == nil)
        #expect(policy.plan(attempt: 1, error: quota).reason.contains("账户额度或套餐不可用"))
        #expect(policy.plan(attempt: 1, error: CancellationError()).wait == nil)
        #expect(policy.plan(attempt: 1, error: ContextWindowExceeded(detail: "超长")).wait == nil)
    }

    @Test("服务端给了「多久后再试」就用它;超过 10 秒的封顶就放弃")
    func retryAfterHonored() {
        let policy = RetryPolicy()
        let asked = CarriedFailure(failure: ModelFailure(kind: .rateLimited, retryAfter: .seconds(3)))
        let plan = policy.plan(attempt: 1, error: asked, random: { 0.5 })
        #expect(plan.wait == .seconds(3))
        #expect(plan.reason.contains("服务端要求等"))
        let tooLong = CarriedFailure(failure: ModelFailure(kind: .rateLimited, retryAfter: .seconds(11)))
        let given = policy.plan(attempt: 1, error: tooLong)
        #expect(given.wait == nil)
        #expect(given.reason.contains("封顶"))
    }

    @Test("重试行落盘的编码:一条旧记录读回不报错(新记录由循环写成 `vela/retry`,只读旧格式这里保解码)")
    func retryLineCodec() throws {
        let record = JournalEntry.Retry(attempt: 3, waitMs: 2_540, reason: "被限流(429)")
        let line = JournalLine(sessionId: "s", seq: 5, timestamp: Date(), entry: .retry(record), timing: nil)
        let decoded = try JSONDecoder().decode(JournalLine.self, from: JSONEncoder().encode(line))
        #expect(decoded.entry == .retry(record))
        #expect(decoded.entry.type == "retry")
        // 旧记录里没有 retry 行:一条旧的照常读回(条目字段与公共字段平铺在同一个对象里)
        let legacy = try JSONDecoder().decode(JournalLine.self, from: Data(
            #"{"callID":"c9","outcome":"approved","reason":"执行命令?","ruleID":null,"seq":1,"sessionId":"s","timestamp":"2026-12-17T00:00:00.000Z","tool":"run_script","type":"gate","waitMs":12}"#.utf8))
        #expect(legacy.entry.type == "gate")
    }

    // MARK: - W1:重试挂钩(循环端到端,现在的循环已会问「请求出错后」)

    @Test("模型先败两次再成:重试两回,会话日志各记一条 vela/retry,任务照常完成")
    func workerRetriesThenSucceeds() async throws {
        let (sessions, root) = try tempJournal()
        defer { try? FileManager.default.removeItem(at: root) }
        let model = ScriptedModel([.fail(ModelFailure(kind: .network)), .fail(ModelFailure(kind: .timedOut)),
                                   .call("click"), .say("好了")])
        let policy = RetryPolicy(baseDelay: .milliseconds(2))
        let result = await worker(model, sessions: sessions, policy: policy).run(task) { _ in }
        #expect(model.requests.count == 4)
        #expect(result.outcome == .completed(conclusion: "好了"))
        let retries = try await retries(sessions, result.journalID)
        #expect(retries.map(\.attempt) == [1, 2])
        // 指数:第二次重试约两倍(基 2 毫秒,±10% 抖动;记录里是毫秒整数,按 attoseconds 整除取整)
        #expect(retries[0].delayMs >= 1 && retries[0].delayMs <= 2)
        #expect(retries[1].delayMs >= 3 && retries[1].delayMs <= 4)
        // 载荷里是出错的原话(循环记的),不再是策略的原因文案
        // 载荷里是出错的原话(循环记的),不再是策略的原因文案
        #expect(retries.map(\.error) == ["服务器坏了(network)", "服务器坏了(timedOut)"])
    }

    @Test("重试用尽:按模型出错交失败,每一回都记了 vela/retry;不值得重试的错当场放弃、不记")
    func workerRetriesExhausted() async throws {
        let (sessions, root) = try tempJournal()
        defer { try? FileManager.default.removeItem(at: root) }
        let model = ScriptedModel([.fail(ModelFailure(kind: .server))])
        let policy = RetryPolicy(maxRetries: 2, baseDelay: .milliseconds(2))
        let result = await worker(model, sessions: sessions, policy: policy).run(task) { _ in }
        guard case .failed(.error, let detail) = result.outcome else { Issue.record("\(result.outcome)"); return }
        #expect(detail?.contains("模型出错") == true)
        #expect(model.requests.count == 3)
        #expect(try await retries(sessions, result.journalID).map(\.attempt) == [1, 2])
        // 不值得重试的:一次就收尾,没有重试记录
        let (plain, plainRoot) = try tempJournal()
        defer { try? FileManager.default.removeItem(at: plainRoot) }
        let rejected = ScriptedModel([.fail(ModelFailure(kind: .rejected))])
        let rejectedResult = await worker(rejected, sessions: plain).run(task) { _ in }
        #expect(rejectedResult.outcome != .completed(conclusion: "好了"))
        #expect(try await retries(plain, rejectedResult.journalID).isEmpty)
        #expect(rejected.requests.count == 1)
    }

    @Test("重试等待中按停止:立刻交「已停止」,不等退避走完;浮窗上那句「第 N 次重试」跟着交回")
    func stopInterruptsBackoffWait() async throws {
        let (sessions, root) = try tempJournal()
        defer { try? FileManager.default.removeItem(at: root) }
        let model = ScriptedModel([.fail(ModelFailure(kind: .server))])
        let policy = RetryPolicy(baseDelay: .seconds(3))
        let clock = ContinuousClock()
        let panel = Panel()
        let run = Task { await worker(model, sessions: sessions, panel: panel, policy: policy).run(task) { _ in } }
        await model.waitForRequests(1)
        try? await clock.sleep(for: .milliseconds(80)) // 已在等 3 秒的退避
        let stopped = clock.now
        run.cancel()
        let result = try #require(await TestWaits.value(run)) // 停止要立刻交回;退化时不挂死,到点报红
        let elapsed = clock.now - stopped
        guard case .failed(.stopped, _) = result.outcome else { Issue.record("\(result.outcome)"); return }
        #expect(elapsed < .seconds(1))
        #expect(try await retries(sessions, result.journalID).map(\.attempt) == [1])
        // 这条路上既没有回复入账、也没有「放弃」的结论:浮窗靠「运行结束」交回,不然一直挂着
        #expect(panel.shown == [.thinking(detail: "模型连不上,第 1 次重试"), .idle])
    }

    @Test("干活 Agent 的浮窗:重试时写明第几次,重试结束(回复入账)交回空闲")
    func workerRetryPanelHandsBack() async {
        let panel = Panel()
        let model = ScriptedModel([.fail(ModelFailure(kind: .network)), .say("好了")])
        let policy = RetryPolicy(baseDelay: .milliseconds(2))
        let result = await worker(model, panel: panel, policy: policy).run(task) { _ in }
        #expect(result.outcome == .completed(conclusion: "好了"))
        #expect(panel.shown == [.thinking(detail: "模型连不上,第 1 次重试"), .idle])
    }

    @Test("干活 Agent 重试又放弃:浮窗不挂着「第 N 次重试」;当场放弃的连报都没报过")
    func workerRetryGiveUpClearsPanel() async {
        let panel = Panel()
        let model = ScriptedModel([.fail(ModelFailure(kind: .rejected))])
        let result = await worker(model, panel: panel).run(task) { _ in }
        guard case .failed(.error, _) = result.outcome else { Issue.record("\(result.outcome)"); return }
        #expect(panel.shown.isEmpty) // 没重试过就没报过浮窗
        // 重试过再放弃的:交回空闲,不挂着
        let retriedPanel = Panel()
        let retried = ScriptedModel([.fail(ModelFailure(kind: .network)), .fail(ModelFailure(kind: .rejected))])
        let policy = RetryPolicy(baseDelay: .milliseconds(2))
        let retriedResult = await worker(retried, panel: retriedPanel, policy: policy).run(task) { _ in }
        guard case .failed(.error, _) = retriedResult.outcome else { Issue.record("\(retriedResult.outcome)"); return }
        #expect(retriedPanel.shown == [.thinking(detail: "模型连不上,第 1 次重试"), .idle])
    }

    @Test("主 Agent:重试记进会话日志(vela/retry),浮窗只在要念的那一轮显示")
    func mainAgentRetriesJournalAndPanel() async throws {
        let (sessions, root) = try tempJournal()
        defer { try? FileManager.default.removeItem(at: root) }
        let model = ScriptedModel([.fail(ModelFailure(kind: .server)), .say("回来了")])
        let panel = Panel()
        let speech = Speech()
        let feed = ChatFeed()
        let main = MainAgentRunner(model: model, tools: FakeWorkerTools(), status: panel, tts: speech,
                                   sessions: sessions, modelName: "m", feed: feed,
                                   retryPolicy: RetryPolicy(baseDelay: .milliseconds(2)))
        main.receive(.person(id: "event:1", source: .voice, transcript: "你好"))
        await main.settle()
        #expect(model.requests.count == 2)
        let session = try #require(main.session)
        let retried = session.records(.retry).compactMap { value -> Int? in
            guard case .object(let fields) = value, case .number(let attempt)? = fields["attempt"] else { return nil }
            return Int(attempt)
        }
        #expect(retried == [1])
        // 语音的那一轮:浮窗写了重试,回复来了显示说话,念出来
        #expect(panel.shown.contains(.thinking(detail: "模型连不上,第 1 次重试")))
        #expect(panel.shown.contains(.speaking(text: "回来了")))
        #expect(speech.spoken == ["回来了"])
    }

    // MARK: - W2:收尾一问

    @Test("到墙:多发一次不带工具的请求,尾部带固定指令;详情换成收尾的文字")
    func wrapUpAtStepLimit() async throws {
        let model = ScriptedModel([.call("click"), .call("click"), .say("已完成:擦了桌面 进行到:一半 还剩:排序 卡在:有张图打不开")])
        let result = await worker(model, maxSteps: 2).run(task) { _ in }
        #expect(model.requests.count == 3)
        guard case .failed(.stepsExhausted, let detail) = result.outcome else { Issue.record("\(result.outcome)"); return }
        #expect(detail == "已完成:擦了桌面 进行到:一半 还剩:排序 卡在:有张图打不开")
        let last = try #require(model.requests.last)
        #expect(last.tools.isEmpty) // 收尾那一问不带工具
        #expect(last.runtimeContext == WrapUpPrompt.atStepLimit) // 记成 perStep,进请求戳
    }

    @Test("原地打转:同样收尾,详情照信号写并接收尾")
    func wrapUpWhenStuck() async throws {
        let model = ScriptedModel([.call("look", ["question": "图里是什么"]), .call("look", ["question": "图里是什么"]),
                                   .call("look", ["question": "图里是什么"]), .call("look", ["question": "图里是什么"]),
                                   .call("look", ["question": "图里是什么"]), .say("卡在:找不到那张图")])
        let tools = FakeWorkerTools(names: ["click", "look"])
        let runner = WorkerAgentRunner(profile: .desktop, occupancy: ScreenOccupancy(), model: model, tools: tools, sensors: BlankScreenSensor(),
                                       approvals: TaskCardApprover(), permissions: PermissionState(),
                                       frontmostBundleID: { nil }, landing: { $0 }, maxSteps: 30)
        let result = await runner.run(task) { _ in }
        #expect(model.requests.count == 6) // 5 步空转 + 1 次收尾
        guard case .failed(.stuck, let detail) = result.outcome else { Issue.record("\(result.outcome)"); return }
        #expect(detail == "连着 3 步调用都被拦下、没有执行,先停下了:卡在:找不到那张图")
        let last = try #require(model.requests.last)
        #expect(last.tools.isEmpty)
        // 如实说为什么停:原地打转不说成到了步数上限(默认就没有上限)
        #expect(last.runtimeContext?.contains("原地打转") == true)
        #expect(last.runtimeContext?.contains("步数上限") == false)
    }

    @Test("模型自己收口与挂钩收口不发收尾;固定指令的四段不变")
    func noWrapUpWhenModelDone() async throws {
        let model = ScriptedModel([.call("click"), .say("做完了")])
        let result = await worker(model).run(task) { _ in }
        #expect(result.outcome == .completed(conclusion: "做完了"))
        #expect(model.requests.count == 2)
        #expect(try #require(model.requests.last).runtimeContext == nil)
        for instruction in [WrapUpPrompt.atStepLimit, WrapUpPrompt.whenStuck] {
            #expect(instruction.contains("已完成、进行到、还剩、卡在哪"))
        }
    }

    @Test("收尾请求自己出错:结局不变,退回原来的详情")
    func wrapUpFailureKeepsOutcome() async {
        let model = ScriptedModel([.call("click"), .call("click"), .fail(ModelFailure(kind: .rejected))])
        let policy = RetryPolicy(maxRetries: 0)
        let result = await worker(model, maxSteps: 2, policy: policy).run(task) { _ in }
        guard case .failed(.stepsExhausted, let detail) = result.outcome else { Issue.record("\(result.outcome)"); return }
        #expect(detail == "已执行 2 步还没做完")
        #expect(model.requests.count == 3)
    }

    @Test("收尾只认到墙与原地打转:截断、做完、挂钩收口都不发")
    func wrapUpOnlyForStepLimitAndStuck() async throws {
        let events = LoopEvents()
        WrapUpPrompt(on: events)
        #expect(try await events.emit(TurnWillEnd(reason: .stepLimit, step: 30)).again != nil)
        #expect(try await events.emit(TurnWillEnd(reason: .stuck, step: 12)).again != nil)
        for reason in [TurnEndReason.truncated, .modelDone, .hook] {
            #expect(try await events.emit(TurnWillEnd(reason: reason, step: 3)).again == nil)
        }
    }

    // MARK: - W3:结局映射

    @Test("被截断的结局:丢过调用交失败、详情是已写的文字;没丢就是结论,末尾注明被截断(会话结局记在 turn/end,不再有 session-end)")
    func truncatedEndings() {
        let withCalls = LoopOutcome(finalText: "我先把桌面的图", lastToolOK: true, hitStepLimit: false, stuck: false,
                                    truncated: true, droppedCalls: 2)
        let failed = WorkerAgentRunner.truncatedEnding(withCalls, usage: nil)
        #expect(failed.result == .failed(.truncated, detail: "我先把桌面的图"))
        #expect(failed.reason == "我先把桌面的图")
        let withoutCalls = LoopOutcome(finalText: "都整理好了", lastToolOK: true, hitStepLimit: false, stuck: false, truncated: true)
        let done = WorkerAgentRunner.truncatedEnding(withoutCalls, usage: nil)
        #expect(done.result == .completed(conclusion: "都整理好了(输出被截断)"))
        let empty = LoopOutcome(finalText: "", lastToolOK: true, hitStepLimit: false, stuck: false, truncated: true)
        #expect(WorkerAgentRunner.truncatedEnding(empty, usage: nil).result == .completed(conclusion: "完成(输出被截断)"))
    }

    @Test("原地打转的详情照信号写:被拦保持现有文字,同参数重复与连续失败各有各的,后面接收尾")
    func stuckDetails() {
        #expect(WorkerAgentRunner.stuckDetail(.refused, finalText: "") == "连着 3 步调用都被拦下、没有执行,先停下了")
        #expect(WorkerAgentRunner.stuckDetail(.refused, finalText: "收尾") == "连着 3 步调用都被拦下、没有执行,先停下了:收尾")
        #expect(WorkerAgentRunner.stuckDetail(.repeatedCall, finalText: "收尾") == "同一个调用连着执行 3 次,第 4 次起被拦下,先停下了:收尾")
        #expect(WorkerAgentRunner.stuckDetail(.repeatedFailure, finalText: "") == "同一个工具连着失败 3 次,先停下了")
    }

    @Test("用量合计:这场会话各条回复的用量加起来,可选的两项有一边没报就不算")
    func usageSumming() throws {
        let first = TokenUsage(input: 100, output: 20, cachedInput: 60, total: 120)
        let second = TokenUsage(input: 50, output: 10, cachedInput: 30, total: 60)
        let session = try SessionLog(id: "usage-sum-\(UUID().uuidString.prefix(8))")
        func reply(_ text: String, usage: TokenUsage?) throws {
            try session.append(.assistantMessage(AssistantMessageData(
                turn: 1, step: 1,
                message: SessionCore.AssistantMessage(id: "a-\(text)", content: [.text(TextBlock(text: text))],
                                                      source: ModelMessageSource(provider: "vela", model: "m")),
                stream: [], usage: usage.map(SessionRequestAssembly.usage))), surfaceOp: .append)
        }
        try reply("一", usage: first)
        try reply("二", usage: second)
        #expect(WorkerAgentRunner.usageSum(in: session) == TokenUsage(input: 150, output: 30, cachedInput: 90, total: 180))
        // 有一边没报缓存:合计里不算
        let partial = try SessionLog(id: "usage-partial-\(UUID().uuidString.prefix(8))")
        try partial.append(.assistantMessage(AssistantMessageData(
            turn: 1, step: 1,
            message: SessionCore.AssistantMessage(id: "a-1", content: [.text(TextBlock(text: "一"))],
                                                  source: ModelMessageSource(provider: "vela", model: "m")),
            stream: [], usage: SessionRequestAssembly.usage(first))), surfaceOp: .append)
        try partial.append(.assistantMessage(AssistantMessageData(
            turn: 1, step: 2,
            message: SessionCore.AssistantMessage(id: "a-2", content: [.text(TextBlock(text: "三"))],
                                                  source: ModelMessageSource(provider: "vela", model: "m")),
            stream: [], usage: SessionRequestAssembly.usage(TokenUsage(input: 50, output: 10, total: 60)))), surfaceOp: .append)
        #expect(WorkerAgentRunner.usageSum(in: partial) == TokenUsage(input: 150, output: 30, total: 180))
        // 一条带用量的都没有为 nil
        #expect(WorkerAgentRunner.usageSum(in: try SessionLog(id: "usage-empty-\(UUID().uuidString.prefix(8))")) == nil)
    }

    @Test("一次运行带用量:结果进收尾记录的接缝(走真循环的合计见文件末尾「一次运行的用量(端到端)」)")
    func runCarriesUsage() throws {
        // usageSum 已由上一条钉住;这里钉结果接缝:WorkerTaskResult.usage 进收尾记录
        let usage = TokenUsage(input: 9, output: 3, cachedInput: 4, total: 12)
        let result = WorkerTaskResult(outcome: .completed(conclusion: "好"), journalID: nil, noticesRead: 0,
                                      noticesUnread: 0, usage: usage)
        #expect(WorkerAgentRunner.runEnd(result, unread: []).usage == usage)
    }

    // MARK: - 主 Agent 的收尾文字与「未处理」标记

    @Test("念出来的话:到墙与原地打转收了尾就念收尾,为空退回原文字;截断念已写的,没写就说被截断")
    func spokenTexts() {
        #expect(MainAgentRunner.spokenText(for: LoopOutcome(finalText: "", lastToolOK: true, hitStepLimit: false, stuck: false)) == "完成")
        // 到墙时念的步数是实际走到的那一步
        #expect(MainAgentRunner.spokenText(for: LoopOutcome(finalText: "", lastToolOK: true, hitStepLimit: true, stuck: false,
                                                            lastStep: 7)) == "已执行 7 步,还没做完")
        #expect(MainAgentRunner.spokenText(for: LoopOutcome(finalText: "还剩一半", lastToolOK: true, hitStepLimit: true,
                                                            stuck: false)) == "还剩一半")
        #expect(MainAgentRunner.spokenText(for: LoopOutcome(finalText: "", lastToolOK: true, hitStepLimit: false,
                                                            stuck: true)) == "原地打转,先停下了")
        #expect(MainAgentRunner.spokenText(for: LoopOutcome(finalText: "", lastToolOK: true, hitStepLimit: false, stuck: false,
                                                            truncated: true)) == "输出被截断,先停下了")
        #expect(MainAgentRunner.spokenText(for: LoopOutcome(finalText: "说到一半", lastToolOK: true, hitStepLimit: false, stuck: false,
                                                            truncated: true)) == "说到一半")
    }

    @Test("一轮没回上:按出错收尾的那一轮,读进账的用户的话标「未处理」;手动停止不在此列")
    func failedTurnMarksInputsUnprocessed() async {
        let model = ScriptedModel([.fail(ModelFailure(kind: .rejected))])
        let feed = ChatFeed()
        let main = MainAgentRunner(model: model, tools: FakeWorkerTools(), status: Panel(), tts: Speech(),
                                   modelName: "m", feed: feed)
        main.receive(.person(id: "event:1", source: .text, transcript: "帮我整理"))
        await main.settle()
        let userRow = feed.messages.first { if case .user = $0.kind { true } else { false } }
        #expect(userRow?.mark == .unprocessed)
        #expect(feed.messages.contains { if case .notice(let text) = $0.kind { text.hasPrefix("出错") } else { false } })
        // 读进账的插队同样标;手动停止(打断)不标
        let stoppedModel = ControlledModel([ControlledModel.call("click")], holding: [1])
        let stopFeed = ChatFeed()
        let stopped = MainAgentRunner(model: stoppedModel, tools: FakeWorkerTools(), status: Panel(), tts: Speech(),
                                      modelName: "m", feed: stopFeed)
        stopped.receive(.person(id: "event:2", source: .text, transcript: "再来一件"))
        await stoppedModel.waitForRequests(1)
        stopped.stop()
        await stopped.settle()
        let rows = stopFeed.messages.filter { if case .user = $0.kind { true } else { false } }
        #expect(rows.count == 1) // 开头那句读进账了:不再标「未处理」
        #expect(rows.allSatisfy { $0.mark == nil })
    }

    // MARK: - W5:标题栏用量

    private func usage(_ used: Int, window: Int = 1_000_000, cachedPercent: Int? = nil) -> ContextUsage {
        ContextUsage(used: used, window: window, cachedPercent: cachedPercent)
    }

    @Test("容量条的数:没有数据是 nil;带用量出占用与缓存命中;运行中前后照旧")
    func contextUsageComposes() async throws {
        var script = try ChatScript()
        let feed = ChatFeed(contextWindow: 1_000_000)
        try feed.follow(script.session, chat: script.chatHandle, inbox: script.inboxHandle, registry: script.registry)
        #expect(feed.contextUsage == nil)
        feed.turnBegan()
        #expect(feed.contextUsage == nil)
        feed.endTurn(.done, reason: nil)
        #expect(feed.contextUsage == nil)
        try script.reply(AssistantMessage(text: "好"), usage: TokenUsage(input: 24_000, output: 500, cachedInput: 21_120, total: 24_500))
        #expect(await feedSettled { feed.contextUsage == usage(24_000, cachedPercent: 88) })
        feed.turnBegan()
        #expect(feed.contextUsage == usage(24_000, cachedPercent: 88))
        feed.endTurn(.done, reason: nil)
        // 没报缓存:没有百分数
        try script.reply(AssistantMessage(text: "又好"), usage: TokenUsage(input: 2_000, output: 100, total: 2_100))
        #expect(await feedSettled { feed.contextUsage == usage(2_000) })
        // 报了 0 就是 0
        try script.reply(AssistantMessage(text: "还好"), usage: TokenUsage(input: 3_000, output: 100, cachedInput: 0, total: 3_100))
        #expect(await feedSettled { feed.contextUsage == usage(3_000, cachedPercent: 0) })
    }

    @Test("占用比例夹在 0…1;窗口改了跟着变;分母、分子是 0 不除零")
    func contextUsageFraction() async throws {
        var script = try ChatScript()
        let feed = ChatFeed(contextWindow: 1_000_000)
        try feed.follow(script.session, chat: script.chatHandle, inbox: script.inboxHandle, registry: script.registry)
        try script.reply(AssistantMessage(text: "好"), usage: TokenUsage(input: 24_000, output: 1, total: 24_001))
        #expect(await feedSettled { feed.contextUsage?.fraction == 0.024 })
        feed.setContextWindow(48_000)
        #expect(feed.contextUsage == usage(24_000, window: 48_000))
        #expect(feed.contextUsage?.fraction == 0.5)
        feed.setContextWindow(8_000) // 占用超过窗口:条满,数字照实
        #expect(feed.contextUsage?.fraction == 1)
        #expect(feed.contextUsage?.used == 24_000)
        #expect(usage(10, window: 0).fraction == 1)
        #expect(usage(-1).fraction == 0)
        try script.reply(AssistantMessage(text: "空"), usage: TokenUsage(input: 0, output: 1, cachedInput: 0, total: 1))
        #expect(await feedSettled { feed.contextUsage?.used == 0 })
        #expect(feed.contextUsage?.fraction == 0)
        #expect(feed.contextUsage?.cachedPercent == nil)
    }

    @Test("取最近一条带用量的回复(投影折出来的):没有数据的旧账不显示;重新开始清掉")
    func contextUsageSeedsFromProjection() async throws {
        var script = try ChatScript()
        try script.say("用户说:「早」")
        try script.reply(AssistantMessage(text: "早"), usage: TokenUsage(input: 900, output: 50, cachedInput: 400, total: 950))
        try script.say("用户说:「嗯」")
        try script.reply(AssistantMessage(text: "好"), usage: TokenUsage(input: 1_200, output: 100, cachedInput: 600, total: 1_300))
        let feed = ChatFeed(contextWindow: 1_000_000)
        try feed.follow(script.session, chat: script.chatHandle, inbox: script.inboxHandle, registry: script.registry)
        #expect(feed.contextUsage == usage(1_200, cachedPercent: 50))
        // 没有一条带用量的回复:不显示
        var bare = try ChatScript()
        try bare.say("用户说:「早」")
        try bare.reply(AssistantMessage(text: "早"))
        let blank = ChatFeed()
        try blank.follow(bare.session, chat: bare.chatHandle, inbox: bare.inboxHandle, registry: bare.registry)
        #expect(blank.contextUsage == nil)
        feed.startOver()
        #expect(feed.contextUsage == nil)
    }

    @Test("读走之后还能标「未处理」:同一 id 回头标得上(一轮没回上的路)")
    func readThenUnprocessed() async throws {
        var script = try ChatScript()
        let feed = ChatFeed()
        try feed.follow(script.session, chat: script.chatHandle, inbox: script.inboxHandle, registry: script.registry)
        try script.receive(id: "event:5", text: "〔打字 · event:5〕\n用户说:「帮我整理」")
        #expect(await feedSettled { feed.messages.last?.mark == .pending })
        try script.inbox.claim(.nextTurn, turn: 1)
        try script.record(id: "event:5", text: "〔打字 · event:5〕\n用户说:「帮我整理」")
        #expect(await feedSettled { feed.messages.last?.mark == nil }) // 开轮读走去掉「待处理」
        feed.markInputsUnprocessed(["event:5"])
        #expect(feed.messages.last?.mark == .unprocessed)
    }

    // MARK: - 端到端(循环的新行为合进来之后)

    private func assistantTexts(_ feed: ChatFeed) -> [String] {
        feed.messages.compactMap { if case .assistant(let text) = $0.kind { text } else { nil } }
    }

    private func notices(_ feed: ChatFeed) -> [String] {
        feed.messages.compactMap { if case .notice(let text) = $0.kind { text } else { nil } }
    }

    /// 等到条件成立(最多 5 秒,到点报红记在调用处)
    private func until(_ condition: @MainActor () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async -> Bool {
        await TestWaits.untilOnMain(sourceLocation: sourceLocation, condition)
    }

    @Test("一次运行的用量(端到端):各条回复的用量挂账,结果里是这次运行的合计;出错的运行带着已花掉的")
    func usageThroughLoop() async {
        let first = TokenUsage(input: 100, output: 20, cachedInput: 60)
        let second = TokenUsage(input: 50, output: 10, cachedInput: 30)
        let done = ScriptedModel([.call("click", usage: first), .sayWithUsage("好了", second)])
        let result = await worker(done).run(task) { _ in }
        #expect(result.outcome == .completed(conclusion: "好了"))
        #expect(result.usage == TokenUsage(input: 150, output: 30, cachedInput: 90, total: 180))
        // 第二问出错收尾:第一问的用量照样带着
        let broke = ScriptedModel([.call("click", usage: first), .fail(ModelFailure(kind: .rejected))])
        let failed = await worker(broke).run(task) { _ in }
        guard case .failed(.error, _) = failed.outcome else { Issue.record("\(failed.outcome)"); return }
        #expect(failed.usage == first)
        // 接口没回报用量:没有
        let bare = ScriptedModel([.say("好了")])
        let plain = await worker(bare).run(task) { _ in }
        #expect(plain.usage == nil)
    }

    @Test("输出被截断(端到端):带着调用被截断交失败、详情是已写的文字,日志的 turn/end 记 maxTokens;没带调用交完成并注明")
    func truncatedThroughLoop() async throws {
        let (sessions, root) = try tempJournal()
        defer { try? FileManager.default.removeItem(at: root) }
        let call = ToolCall(id: "c-click", name: "click", arguments: .object([:]))
        let withCalls = ScriptedModel([.truncated("先打开", calls: [call])])
        let failed = await worker(withCalls, sessions: sessions).run(task) { _ in }
        #expect(failed.outcome == .failed(.truncated, detail: "先打开"))
        // 日志上的收尾:输出被截断记 maxTokens(ADR-0033 第 11.3 节)
        let events = try await sessions.events(of: try #require(failed.journalID))
        let turnEnd = events.compactMap { event -> TurnEndData? in
            guard case .turnEnd(let data) = event.data else { return nil }
            return data
        }.last
        #expect(turnEnd?.reason == .maxTokens)
        // 没带调用:已写的就是结论,交完成,结论末尾注明被截断
        let bare = ScriptedModel([.truncated("桌面整理完了")])
        let completed = await worker(bare).run(task) { _ in }
        #expect(completed.outcome == .completed(conclusion: "桌面整理完了(输出被截断)"))
    }

    @Test("主 Agent 的收尾:输出被截断时消息列表出一行「输出被截断」,已写的字照常上屏")
    func truncatedNoticeInFeed() async {
        let model = ScriptedModel([.truncated("说到一半")])
        let feed = ChatFeed()
        let main = MainAgentRunner(model: model, tools: FakeWorkerTools(), status: Panel(), tts: Speech(),
                                   modelName: "m", feed: feed)
        main.receive(.person(id: "event:1", source: .text, transcript: "你好"))
        await main.settle()
        #expect(assistantTexts(feed) == ["说到一半"])
        #expect(notices(feed).last == "输出被截断")
    }

    @Test("吐了字之后断流、重试成功:消息列表里不留那一半,只有完整的回复;重试用尽也不留")
    func brokenStreamLeavesNoDraft() async {
        let model = ScriptedModel([.breakAfter("吐了一半", ModelFailure(kind: .network)), .say("完整的话")])
        let feed = ChatFeed()
        let main = MainAgentRunner(model: model, tools: FakeWorkerTools(), status: Panel(), tts: Speech(),
                                   modelName: "m", feed: feed, retryPolicy: RetryPolicy(baseDelay: .milliseconds(2)))
        main.receive(.person(id: "event:1", source: .text, transcript: "你好"))
        await main.settle()
        #expect(assistantTexts(feed) == ["完整的话"])
        // 吐了一半之后当场放弃(不值得重试):那一半同样不留
        let rejected = ScriptedModel([.breakAfter("又吐了一半", ModelFailure(kind: .rejected))])
        let other = ChatFeed()
        let second = MainAgentRunner(model: rejected, tools: FakeWorkerTools(), status: Panel(), tts: Speech(),
                                     modelName: "m", feed: other)
        second.receive(.person(id: "event:2", source: .text, transcript: "再来"))
        await second.settle()
        #expect(assistantTexts(other).isEmpty)
        #expect(notices(other).contains { $0.hasPrefix("出错") })
    }

    @Test("说话说到一半被停止:已说的半句留在消息列表里(只留一条),后面是「已打断」;日志上有它,带「被打断」标记")
    func stoppedSpeechStaysOnce() async throws {
        let model = ScriptedModel([.hold("我先说一半")])
        let feed = ChatFeed()
        let main = MainAgentRunner(model: model, tools: FakeWorkerTools(), status: Panel(), tts: Speech(),
                                   modelName: "m", feed: feed)
        main.receive(.person(id: "event:1", source: .text, transcript: "你好"))
        let shown = await until { self.assistantTexts(feed) == ["我先说一半"] }
        #expect(shown)
        main.stop()
        await main.settle()
        #expect(assistantTexts(feed) == ["我先说一半"])
        #expect(notices(feed).last == "已打断")
        let session = try #require(main.session)
        let spoken = session.snapshotEvents().last { event in
            guard case .assistantMessage(let data) = event.data else { return false }
            return SessionRequestAssembly.reply(from: data.message.content).text == "我先说一半"
        }
        guard case .assistantMessage(let data)? = spoken?.data else {
            Issue.record("被打断的半句应当入账")
            return
        }
        #expect(data.interrupted == true)
    }
}
