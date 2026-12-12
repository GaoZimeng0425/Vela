import Foundation
import AgentCore
import Transcriber
import StatusSurface
import Speaker

/// Agent 会话编排(spec §3.3):收音 → AgentLoop → 播报。
///
/// 本类只管「这次会话的输入输出」:用户原话进日志、循环事件映射到面板、收口播报。
/// 循环本身在 AgentCore.AgentLoop;门控是执行器中间件(GatedExecutor + PanelApprover),
/// 每次 run 新建 = 会话内放行记忆天然按会话隔离(ADR-0008)。
@MainActor
public final class AgentFlow: SessionMode {
    private let transcriber: any Transcribing
    private let model: any LanguageModel
    private let tools: any ToolExecuting
    private let sensors: any Sensing
    private let status: any StatusPresenting
    private let sound: any FeedbackSounding
    private let tts: any SpeechSynthesizing
    private let gate: any GateKeeping
    private let approver: PanelApprover
    /// 执行时刻的前台 bundle id(门控终端规则用;组装层注入)
    private let frontmostBundleID: @Sendable () async -> String?
    /// 当前焦点的选中文字(非空 → 先试 Edit 快路径)
    private let selectedText: @Sendable () async -> String
    /// 多步上限(防大脑无限连环;到达即收口播报)。2026-11-05 由 5 调到 30:每步只放一个动作,5 步实际只够 3-4 个动作
    private let maxSteps: Int
    /// 距上次运行结束超过它,清放行记忆与状态块的任务态(只管这两样,不再管账——账是一本长期会话,一直接着;
    /// ADR-0024 4.3 第 1 条)。now 注入便于测试
    private let approvalAndContextResetWindow: TimeInterval
    private let now: @Sendable () -> TimeInterval
    /// 会话记录(ADR-0020;nil = 不记,单测默认)
    private let journal: SessionJournal?
    /// 决策模型名(记进会话记录)
    private let modelName: String?
    /// 会话结束时解除指点钉住的元素(ADR-0019;组装层接 AXSnapshotter.releasePointing)
    private let releasePointing: @Sendable () -> Void
    /// 对话窗口的消息列表(ADR-0021;nil = 没有窗口,单测默认)
    private let feed: ChatFeed?
    /// 放行记忆:跨运行保留,距上次运行结束超过 `approvalAndContextResetWindow` 才清(ADR-0008 / ADR-0014)
    private let approvalMemory = ApprovalMemory()
    /// 上次会话结束时刻(时间窗计时基准;从会话记录恢复)
    private var lastEndedAt: TimeInterval?
    /// 上次有日志的会话 id(延续时记进 continuation)
    private var lastSessionID: String?
    /// 最近一次会话的完整日志(工单 13;收口/步尽=outcome.conversation,中止=LoopAborted.conversation)。
    public private(set) var lastLog: Conversation?
    /// 账上已有、会话记录里还没有的条目(重启时给没有结果的工具调用补的「已取消」);下一次运行开头补记
    private var unjournaledEntries: [LedgerEntry] = []

    /// 在跑的这次运行的收件口(ADR-0024 4.4;nil = 没有在跑的运行,来的话开新运行)
    private var inbox: AgentInbox?
    /// 在跑的这次运行的记录端(收件旁注写到这里)
    private var activeRecorder: AgentRecorder?

    /// 本轮模型已流式吐出的文字(面板「思考中」形态实时显示)
    private var streamedText = ""
    /// 会话级已知事实(状态块 v1):已知应用/前台轨迹/已发现元素;每轮现画 <vela:ctx> 经 runtimeContext 沉到请求尾部
    private let context: ContextState
    /// 前台应用名(状态块轨迹采样;组装层注入)
    private let frontmostName: @Sendable () -> String?
    /// 步边界上的压缩检查(ADR-0024 4.8;工具结果瘦身 `ToolResultSlimming`);默认不压缩,由组装根按模型窗口配置
    private let compactor: any Compacting

    public init(
        transcriber: any Transcribing,
        model: any LanguageModel,
        tools: any ToolExecuting,
        sensors: any Sensing,
        status: any StatusPresenting,
        sound: any FeedbackSounding = NoopSoundFeedback(),
        tts: any SpeechSynthesizing = NoopSpeechSynthesizer(),
        gate: any GateKeeping = RuleTableGateKeeper(),
        maxSteps: Int = 30,
        approvalTimeout: Duration = .seconds(30),
        frontmostBundleID: @escaping @Sendable () async -> String? = { nil },
        selectedText: @escaping @Sendable () async -> String = { "" },
        approvalAndContextResetWindow: TimeInterval = 1_800,
        now: @escaping @Sendable () -> TimeInterval = { Date().timeIntervalSince1970 },
        journal: SessionJournal? = nil,
        modelName: String? = nil,
        releasePointing: @escaping @Sendable () -> Void = {},
        feed: ChatFeed? = nil,
        context: ContextState = ContextState(),
        frontmostName: @escaping @Sendable () -> String? = { nil },
        compactor: any Compacting = NoCompaction()
    ) {
        self.transcriber = transcriber
        self.model = model
        self.tools = tools
        self.sensors = sensors
        self.status = status
        self.sound = sound
        self.tts = tts
        self.gate = gate
        self.approver = PanelApprover(status: status, timeout: approvalTimeout)
        self.frontmostBundleID = frontmostBundleID
        self.selectedText = selectedText
        self.maxSteps = maxSteps
        self.approvalAndContextResetWindow = approvalAndContextResetWindow
        self.now = now
        self.journal = journal
        self.modelName = modelName
        self.releasePointing = releasePointing
        self.feed = feed
        self.context = context
        self.frontmostName = frontmostName
        self.compactor = compactor
        // 重启恢复:从会话记录按账序号重建整本账(含放行记忆;ADR-0024 4.8、ADR-0020)
        if let seed = journal?.lastAgentChain() {
            lastLog = seed.conversation
            unjournaledEntries = seed.unjournaledEntries
            lastEndedAt = seed.endedAt
            lastSessionID = seed.sessionId
            approvalMemory.replaceAll(seed.grantedRuleIDs)
            feed?.seed(seed.conversation, unread: seed.unreadInputs)  // 对话窗口显示整本账的原样投影(ADR-0021);没读到的标「未处理」
            if case let issues = seed.conversation.foldIssues, !issues.isEmpty {
                Self.dbg("账面警告(重启重建):" + issues.map(\.description).joined(separator: ";"))
            }
        }
    }

    // MARK: - SessionMode

    /// 按下开收音 → 松键出终稿 → 循环 → 播报。被抢占/打断:关麦、停循环、停播报。
    public func run(until release: ReleaseSignal) async {
        defer { releasePointing() }  // 收音期就被打断/出错也必卸指点(ADR-0019 不变量;重复解除无害)
        let started = ContinuousClock.now
        status.show(.dictating(partial: ""))   // 空 partial → 浮窗出「正在听…」占位
        sound.playStart()
        let beginError: Error?
        var partials: Task<Void, Never>?
        do {
            let stream = try await transcriber.begin()  // 先开麦,再写记录:记录的磁盘 I/O 不挡第一个字
            // 按住期间实时显示识别到的字(与听写同款),说错了能马上看出来
            partials = Task { [status] in
                for await partial in stream where !partial.text.isEmpty {
                    status.show(.dictating(partial: partial.text))
                }
            }
            beginError = nil
        } catch {
            beginError = error
        }
        defer { partials?.cancel() }
        let recorder = await openRecorder(started: started)
        if let beginError {
            status.show(.error("Agent 启动失败:\(beginError.localizedDescription)"))
            sound.playError()
            await recorder.end(.failed, reason: "启动失败:\(beginError.localizedDescription)")
            return
        }
        await release.wait()
        guard let transcript = await finalizeUtterance(recorder: recorder, started: started, partials: partials) else { return }
        status.showHeard(transcript)  // 松手后原话常驻浮窗顶部(Esc 可随时打断)
        guard !Task.isCancelled else {
            status.show(.idle)
            await recorder.end(.interrupted)
            return
        }
        await perform(transcript: transcript, pointed: [], recorder: recorder, source: .voice)
    }

    /// 松键出终稿并记进会话记录(含录音),只交回文字——录音不随会话带进 Agent 循环。
    /// 失败时已写收尾并提示,返回 nil。
    /// `partials`:按住期间显示部分结果的任务——成功时排空(终稿返回前流已终止,免得迟到的部分结果
    /// 盖掉后面的形态);失败时直接停掉(接口不保证抛错时流已终止,等它会卡住整场)。都在显示结果之前。
    private func finalizeUtterance(
        recorder: AgentRecorder, started: ContinuousClock.Instant, partials: Task<Void, Never>?
    ) async -> String? {
        let released = ContinuousClock.now
        let final: FinalTranscript
        do {
            final = try await transcriber.endAndFinalize()  // 取消也要关麦,释放给下一个会话
            await partials?.value
        } catch {
            partials?.cancel()
            await partials?.value
            status.show(.error("Agent 收音失败:\(error.localizedDescription)"))
            sound.playError()
            await recorder.end(.failed, reason: "收音失败:\(error.localizedDescription)")
            return nil
        }
        await recorder.record(.utterance(.init(
            text: final.text, degraded: final.degraded, segments: final.segments,
            holdMs: started.duration(to: released).milliseconds, finalizeMs: released.duration(to: .now).milliseconds)),
            audio: final.audio)
        return final.text
    }

    /// 全管道(VELA_AGENT_DEMO 调试入口/单测直入;跳过收音)。
    /// 单会话由 SessionCoordinator 保证,这里不再自带重入守卫。
    /// `pointed`:本次会话的指点(ADR-0019),话级对齐——整句配全部;会话结束(含任何提前返回)解除钉住。
    public func run(transcript: String, pointed: [PointingInput] = []) async {
        await perform(transcript: transcript, pointed: pointed, recorder: await openRecorder(started: .now), source: .voice)
    }

    /// 对话窗口发来的文字(ADR-0021):与语音同一条对话、同一套延续;回复已在窗口里,不语音播报。
    public func run(typed text: String) async {
        await perform(transcript: text, pointed: [], recorder: await openRecorder(started: .now, input: .text), source: .text)
    }

    /// 对话窗口打字插队(ADR-0024 4.4):有运行在跑就进它的插队格、上屏标「待处理」、记旁注,返回 true——
    /// 不打断正在进行的回话与工具,下一个步边界读到。没有在跑的运行(或它已被停止、正在收尾)返回 false,
    /// 由调用方开新的一轮。
    public func steer(typed text: String) -> Bool {
        let message = InboxMessage(id: UUID().uuidString, text: PointingMessage.render(transcript: text, pointed: []))
        guard let inbox, inbox.steer(message) else { return false }
        // 旁注与放进格在同一段主线程同步代码里:循环读走它的事件要回到主线程才入队,旁注一定先落盘
        activeRecorder?.note(message, slot: .steer, source: .text)
        feed?.addPendingInput(id: message.id, text: text, source: .text)
        return true
    }

    private func perform(transcript: String, pointed: [PointingInput], recorder: AgentRecorder, source: ChatFeed.Source) async {
        defer { releasePointing() }
        guard !transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            status.show(.speaking(text: "(没听到内容)"))
            sound.playError()
            status.show(.idle)
            await recorder.end(.empty)
            return
        }
        // 收件口随这次运行开、随它关(ADR-0024 4.4):运行中打的字进插队格,不再打断这一轮
        let inbox = AgentInbox()
        self.inbox = inbox
        activeRecorder = recorder
        defer {
            if self.inbox === inbox {
                self.inbox = nil
                activeRecorder = nil
            }
        }
        let opening = OpeningInput(text: transcript, source: source,
                                   said: PointingMessage.render(transcript: transcript, pointed: pointed))
        // 被取消(Esc / 点按 / 抢占)那一刻就关上收件口:之后来的话开新的运行,不落进要作废的格子
        let (outcome, reason) = await withTaskCancellationHandler {
            await serve(opening, inbox: inbox, recorder: recorder)
        } onCancel: {
            inbox.close()
        }
        await recorder.end(outcome, reason: reason, rules: approvalMemory.snapshot)
    }

    /// 开场那一句:窗口里显示的原话、来源,以及入账的写法。
    private struct OpeningInput {
        let text: String
        let source: ChatFeed.Source
        let said: String
    }

    /// 一轮的结局与做完之后的账(下一轮接着这本账往下记)。
    private struct TurnResult {
        let outcome: JournalEntry.SessionEnd.Outcome
        let reason: String?
        let ledger: Conversation
    }

    /// 首轮 → 收件口里的逐条各开一轮(ADR-0024 4.4 第 3 条)→ 返回这一场里最严重的一轮的结局(记进 session-end)。
    /// 一次运行内各轮共用 serve 手里的这本账:不走跨运行的放行清理判定(不会因上一轮出错清掉放行记忆)。
    /// 放行被拒、出错只结束那一轮,格里的照常处理;只有这次运行真被取消(手动停止)才作废两格、标「未处理」(第 6、8 条)——
    /// 模型或工具自己抛的取消不算。中间各轮的回答只进消息列表、不播报(语音只播开场那一轮)。
    private func serve(_ opening: OpeningInput, inbox: AgentInbox, recorder: AgentRecorder)
        async -> (JournalEntry.SessionEnd.Outcome, String?) {
        let start = await openingConversation(opening, recorder: recorder)
        var turn = await runTurn(start, opening: opening, inbox: inbox, recorder: recorder)
        var worst = turn
        while !Task.isCancelled, let next = inbox.takeNextTurn() {
            feed?.startQueuedTurn(inputIDs: next.map(\.id))
            var ledger = turn.ledger
            for message in next { await recorder.read(message, seq: ledger.append(.user(message.text))) }
            turn = await runTurn(ledger, opening: nil, inbox: inbox, recorder: recorder)
            if Self.severity(turn.outcome) >= Self.severity(worst.outcome) { worst = turn }
        }
        if Task.isCancelled {
            feed?.markInputsUnprocessed(inbox.discardAll().map(\.id))
        }
        return (worst.outcome, worst.reason)
    }

    /// 开场那一轮的账:接着这本长期会话往下记(ADR-0024 4.3 第 1 条:没有时间窗、没有条数截断)。
    /// 距上次运行结束超过 `approvalAndContextResetWindow` 只清放行记忆与状态块任务态,账照旧接着;
    /// 清理先于执行器:不能误清本场(Edit 快路径)的放行。
    private func openingConversation(_ opening: OpeningInput, recorder: AgentRecorder) async -> Conversation {
        var conversation = lastLog ?? Conversation()
        // 重启时补的「已取消」结果已在账上,随这次运行补记进会话记录
        for entry in unjournaledEntries { await recorder.record(ledger: entry) }
        unjournaledEntries = []
        if let from = lastSessionID {
            await recorder.record(.continuation(.init(from: from, seedItems: conversation.items.count)))
        }
        if Self.isStale(lastEndedAt: lastEndedAt, now: now(), window: approvalAndContextResetWindow) {
            approvalMemory.reset()
            await context.beginNewConversation()  // 状态块:任务态(轨迹/已发现元素/前台)丢弃,已知应用保留(机器事实)
            Self.dbg("距上次运行超过 \(Int(approvalAndContextResetWindow / 60)) 分钟:清放行记忆与状态块任务态,账照旧接着")
        }
        conversation.append(.user(opening.said))
        feed?.startTurn(opening.text, source: opening.source)
        return conversation
    }

    /// 一轮:执行器链 → 改写快路径(只开场那一轮)/ 循环 → 收口。`conversation` 已含这一轮新入账的 user 条目。
    private func runTurn(_ conversation: Conversation, opening: OpeningInput?, inbox: AgentInbox, recorder: AgentRecorder)
        async -> TurnResult {
        let executor = GatedExecutor(
            inner: tools, gate: gate, approver: approver, frontmostBundleID: frontmostBundleID, memory: approvalMemory,
            onDecision: { decision in await recorder.gate(decision) })
        // 连环 look 预算(2026-11-09 实测:打字后连开 4 次 look 核实,纯浪费约 60s)——
        // 打字/点击核实优先看下轮观察;观察看不到(自绘控件)最多 look 一次,连环空转物理拦截。
        // 注:Edit 快路径(rewriteSelection)直调 GatedExecutor,不过预算层——
        // 将来把预算扩到 type_text 等快路径工具时,须让快路径同走 budgeted。
        // 状态块(2026-11-10):前台轨迹装饰器在每个工具前后采样前台,回执进 <vela:ctx>;
        // 链序:budget(拦空转,不进 confirm)→ tracking(采样前台;被 gate 拒的调用也过采样,
        // 只恒更新前台这一环境事实,不会误记轨迹)→ gate(安全门)→ 注册表。
        let tracking = ContextTrackingExecutor(inner: executor, state: context, frontmostName: frontmostName)
        let budgeted = StreakBudgetExecutor(inner: tracking, budgets: ["look": 2])
        let loop = AgentLoop(model: model, tools: budgeted, sensors: sensors, system: Self.systemPrompt, maxSteps: maxSteps,
                             context: context, inbox: inbox, compactor: compactor, modelName: modelName)
        let turn = await drive(
            rewriting: opening?.text, conversation: conversation, executor: executor, loop: loop, recorder: recorder,
            speaks: opening?.source == .voice)
        // 到步数上限:两格不清,插队格里没读的挪到排队格末尾,各开新一轮(ADR-0024 4.4 第 8 条)
        if turn.outcome == .stepLimit { inbox.moveSteerToFollowUp() }
        feed?.endTurn(turn.outcome, reason: turn.reason)
        return turn
    }

    /// 改写快路径 → 循环 → 收口;返回这一轮的结局与做完之后的账(出错、中止也带回已入账的部分,并记下延续基准)。
    /// `rewriting`:开场那句原话(只有开场那一轮试改写快路径,并在这里记它的 user 条目)。
    private func drive(
        rewriting transcript: String?, conversation: Conversation, executor: GatedExecutor, loop: AgentLoop,
        recorder: AgentRecorder, speaks: Bool
    ) async -> TurnResult {
        func finish(_ outcome: JournalEntry.SessionEnd.Outcome, _ reason: String?, _ ledger: Conversation) -> TurnResult {
            lastLog = ledger
            persist(recorder.sessionID)
            return TurnResult(outcome: outcome, reason: reason, ledger: ledger)
        }
        // 进循环前就结束(改写成功或改写阶段被拒/出错/打断):开场那句没被循环回答,交回的账去掉它
        // 按账条目去掉(开场那句是最后一条 append):保留序号与替换标记,不经原样投影重建
        let beforeOpening = transcript == nil ? conversation
            : (try? Conversation(entries: Array(conversation.entries.dropLast()))) ?? Conversation(items: Array(conversation.items.dropLast()))
        do {
            if let transcript {
                if try await rewriteSelection(transcript, executor: executor, recorder: recorder) {
                    return TurnResult(outcome: .rewritten, reason: nil, ledger: beforeOpening)
                }
                if let said = conversation.entries.last, case .item(.user, .append) = said.kind {
                    await recorder.record(ledger: said)
                }
            }
            let outcome = try await loop.run(conversation) { [weak self] event in
                await self?.present(event)
                await self?.feed?.handle(event)
                await recorder.observe(event)
            }
            let turn = finish(outcome.hitStepLimit ? .stepLimit : .done, nil, outcome.conversation)
            await conclude(outcome, speaks: speaks)
            return turn
        } catch let aborted as LoopAborted {
            // 工单 13:中止日志已配对,AgentFlow 持有(多轮追问复用的前提);面板行为与旧分流一致
            if let denied = aborted.underlying as? GateDenied {
                Self.dbg("门控被拒/超时,取消整个任务")
                showDenied(denied)
                return finish(.denied, denied.reason, aborted.conversation)
            }
            if aborted.underlying is CancellationError {
                Self.dbg("打断:\(aborted.reason);中止日志 \(aborted.conversation.items.count) 项已配对")
                status.show(.idle)
                return finish(.interrupted, aborted.reason, aborted.conversation)
            }
            let reason = showFailure(aborted.underlying)
            // 模型请求出错也照样接着这本账(ADR-0024 4.8:只追加、不偷偷丢历史):已入账的条目都已带账序号落盘,
            // 运行期回退到「上次正常收尾」会让下一场重用这些序号,与重启读回的账对不上
            return finish(.failed, reason, aborted.conversation)
        } catch let denied as GateDenied {
            // 改写快路径等在循环外直调 executor 的门控拒绝(循环内的已由 LoopAborted 分流)
            Self.dbg("门控被拒/超时,取消整个任务")
            showDenied(denied)
            return TurnResult(outcome: .denied, reason: denied.reason, ledger: beforeOpening)
        } catch is CancellationError {
            status.show(.idle)
            return TurnResult(outcome: .interrupted, reason: nil, ledger: beforeOpening)
        } catch {  // 改写快路径的模型请求出错:同上,不存为上次对话
            return TurnResult(outcome: .failed, reason: showFailure(error), ledger: beforeOpening)
        }
    }

    private func showDenied(_ denied: GateDenied) {
        status.show(.speaking(text: "已取消:\(denied.reason)"))
        sound.playError()
        status.show(.idle)
    }

    /// 出错提示;返回记进收尾的原因。
    private func showFailure(_ error: Error) -> String {
        Self.dbg("大脑出错: \(error)")
        status.show(.error("大脑出错:\(error.localizedDescription)"))
        sound.playError()
        status.show(.idle)
        return "大脑出错:\(error.localizedDescription)"
    }

    // MARK: - 会话延续(ADR-0014)

    /// 会话结束(收口/步尽/中止)时记下延续基准;日志本身已逐条进会话记录(ADR-0020)。
    private func persist(_ sessionID: String?) {
        lastEndedAt = now()
        lastSessionID = sessionID
    }

    // MARK: - 会话记录(ADR-0020)

    private func openRecorder(started: ContinuousClock.Instant, input: ChatFeed.Source = .voice) async -> AgentRecorder {
        let start = JournalEntry.SessionStart(kind: .agent, frontApp: await frontmostBundleID(), model: modelName, input: input.rawValue)
        let tape = await journal?.open(start)
        return AgentRecorder(tape: tape, model: modelName, started: started, journal: journal, segmentStart: start)
    }

    // MARK: - Edit 快路径

    /// 有选区时先试改写:改写成功 → type_text 覆盖选区(经门控)并收尾,返回 true;
    /// 无选区/选区过长/模型判定不是改写 → 返回 false,由调用方进 Agent 循环。
    private func rewriteSelection(_ transcript: String, executor: GatedExecutor, recorder: AgentRecorder) async throws -> Bool {
        let selection = await selectedText()
        guard !selection.isEmpty, selection.count <= SelectionRewrite.maxSelection else { return false }
        status.show(.thinking(detail: ""))
        let rewriter = SelectionRewrite(model: model)
        guard let text = try await rewriter.rewrite(selection: selection, instruction: transcript, onText: { [weak self] partial in
            await self?.showDraft(partial)
        }) else {
            Self.dbg("Edit 快路径:不是改写指令,转交 Agent")
            await recorder.record(.rewrite(.init(selection: selection, instruction: transcript, output: nil, ok: nil)))
            return false
        }
        try Task.checkCancellation()
        status.show(.executing(label: "改写选中文字", awaitingApproval: false))
        let result = try await executor.execute(ToolCall(id: "edit-selection", name: "type_text", args: ["text": text]))
        await recorder.record(.rewrite(.init(selection: selection, instruction: transcript, output: text, ok: result.ok)))
        if result.ok {
            sound.playSuccess()
            status.show(.speaking(text: "已改写选中文字"))
        } else {
            sound.playError()
            status.show(.error("改写失败:\(result.detail)"))
        }
        status.show(.idle)
        return true
    }

    private func showDraft(_ text: String) {
        // 尾部 80 字符的流式思考;被截的前面补省略号,避免读起来像破句
        let tail = text.suffix(80)
        status.show(.thinking(detail: text.count > 80 ? "…\(tail)" : String(tail)))
    }

    // MARK: - 循环事件 → 面板

    private func present(_ event: LoopEvent) {
        switch event {
        case .thinking(let step):
            Self.dbg("[步\(step)] 思考")
            streamedText = ""
            status.show(.thinking(detail: ""))
        case .textDelta(let text):
            streamedText += text
            showDraft(streamedText)
        case .executing(let step, let call):
            status.show(.executing(label: "[\(step)/\(maxSteps)] \(call.name) \(call.argumentSummary)", awaitingApproval: false))
        case .toolFinished(let call, let result):
            Self.dbg("执行 \(call.name): \(result)")
        case .appended, .inputRead, .compactionAppended, .requestAppended:
            break
        }
    }

    private func conclude(_ outcome: LoopOutcome, speaks: Bool) async {
        let say: String
        if outcome.hitStepLimit {
            say = outcome.finalText.isEmpty ? "已执行 \(maxSteps) 步,还没做完" : "已执行 \(maxSteps) 步:\(outcome.finalText)"
        } else {
            say = outcome.finalText.isEmpty ? "完成" : outcome.finalText
        }
        if outcome.lastToolOK { sound.playSuccess() } else { sound.playError() }
        status.show(.speaking(text: say))
        if speaks { await tts.speak(say.replacingOccurrences(of: "\n", with: "。")) }
        status.show(.idle)
    }

    /// nonisolated:落盘等后台路径也要打点(FileHandle.stderr 写是线程安全的)。
    /// public:组装层同款调试打点复用这一份(别再造 dbg 副本)。
    public nonisolated static func dbg(_ message: String) {
        if ProcessInfo.processInfo.environment["VELA_DEBUG_EVENTS"] == "1" {
            FileHandle.standardError.write("[vela-agent] \(message)\n".data(using: .utf8)!)
        }
    }
}
