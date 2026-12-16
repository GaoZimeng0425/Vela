import Foundation

/// 传感器:每轮决策前产出一次新鲜观察(工具执行后屏幕已变,ADR-0010)。
public protocol Sensing: Sendable {
    func observe() async -> Observation
}

/// 循环进度事件(UI 订阅;循环本身不认识任何界面)。
public enum LoopEvent: Sendable, Equatable {
    case thinking(step: Int)
    case textDelta(String)
    case executing(step: Int, call: ToolCall)
    case toolFinished(call: ToolCall, result: ToolResult)
    /// 日志刚追加了一条 append 条目(每次追加都报,含中止补配对;会话记录逐条落盘的来源,ADR-0020)。
    /// 带着账序号(会话记录落账序号,重启按它原样重建)与模型回复的请求戳。
    /// 例外:从收件口读走的输入走 `inputRead`,不再重复报 `appended`
    case appended(LedgerEntry)
    /// 步边界从插队格读走一条输入,已入账成 `.user(message.text)`,账序号 `seq`(ADR-0024 4.4 第 9 条:
    /// 被读走的那一步才入账;带着事件 id,会话记录据此把条目与进格时的旁注对上)
    case inputRead(InboxMessage, seq: Int)
    /// 发请求前追加了一条请求配置(ADR-0024 4.8 第 9 条):每个记录文件段的第一次请求、配置变了、压缩成功之后各记一条。
    /// 不进任何投影,只给会话记录落盘
    case requestAppended(LedgerEntry)
    /// 压缩口在步边界追加了一条不进原样投影的账条目:替换条目(瘦身短版、检查点)或压缩记录
    /// (ADR-0024 4.8 第 1、2、6 条)。给人看的视图(消息列表、会话记录的条目流)不显示它;
    /// 带着序号与标记,替换关系由订阅方自行落盘
    case compactionAppended(LedgerEntry)
}

/// 一次循环的结局。
public struct LoopOutcome: Sendable, Equatable {
    /// 完整日志(含全部观察)
    public let conversation: Conversation
    /// 收口文本(步数用尽时为最后一条回复的文本)
    public let finalText: String
    /// 最后一个工具是否成功(无工具 = true)
    public let lastToolOK: Bool
    /// 是否因步数上限被强制收口
    public let hitStepLimit: Bool
    /// 是否因原地打转提前收口:连着 `AgentLoop.stuckStepLimit` 步,这一步的调用都在执行前被拦下(效果 refused)
    public let stuck: Bool
}

/// 中止(打断 / 拒绝放行)的交付形态(工单 13):日志已配对(每个调用都有结果,
/// 未执行的补「已取消:原因」),随错误完整交出;`underlying` 保留原语义供分流
/// (CancellationError = 打断归 idle,GateDenied = 已取消播报)。
public struct LoopAborted: Error {
    public let conversation: Conversation
    public let reason: String
    public let underlying: Error

    public init(conversation: Conversation, reason: String, underlying: Error) {
        self.conversation = conversation
        self.reason = reason
        self.underlying = underlying
    }

    /// 模型请求出错(账尾停在发请求之前,没有回复)
    public static let modelErrorReason = "模型出错"
    /// 执行器抛出放行被拒、取消以外的错误(这个调用与同批余下已配对)
    public static let toolErrorReason = "工具出错"
}

/// 全仓唯一的 Agent 循环:观察 → 决策 → 执行 → 回喂,直到模型不再调用工具、步数用尽,或原地打转。
/// 门控、界面、模型选择都不在这里——分别由执行器装饰、事件回调、LanguageModel 实现承担。
public struct AgentLoop: Sendable {
    private let model: any LanguageModel
    private let tools: any ToolExecuting
    /// 每步发请求前的屏幕观察;nil = 不观察(主 Agent 只派活、不看屏幕,ADR-0024 第 6 节),这一步不追加观察条目
    private let sensors: (any Sensing)?
    private let system: String
    /// 连着几步都没有执行(调用全被拦下,效果 refused)就提前收口,结局 `stuck`(ADR-0024 4.4 第 8 条)。
    /// 2026-12-16 起:被拦的调用以前与普通失败一样回喂、照扣一步,模型换问法重发能把 30 步全耗在被拦上
    public static let stuckStepLimit = 3

    /// 循环步数上限(默认 30,2026-11-05 由 5 调大:每步只放一个动作,5 步不够真实任务;
    /// 收口以打断+门控为主,墙只作保险丝)
    private let maxSteps: Int
    /// 一轮最多执行几个调用(默认 1):GUI 动作每一步都应基于最新观察;
    /// 也堵住「同批里先切前台、门控读到的还是旧 app」的检查-执行错位(评审 H1)
    private let maxCallsPerTurn: Int
    /// 请求尾部的现画状态(状态块):每轮现画一份经 runtimeContext 沉到请求尾部,不进历史;nil = 无状态块。
    /// 屏幕类 agent 传 ContextState,主 Agent 传在途任务表(RuntimeContextProviding)
    private let context: (any RuntimeContextProviding)?
    /// 记忆目录(ADR-0024 4.9 第 10 条):每步现画一份,接在状态块之后沉到请求尾部,不进历史;原文记进请求配置
    /// (变了才重记一条),回复的请求戳经 requestSeq 指向它。nil = 不带(只有主 Agent 带)
    private let memoryCatalog: (any RuntimeContextProviding)?
    /// 本次运行的收件口(ADR-0024 4.4);nil = 不收运行中的新输入
    private let inbox: AgentInbox?
    /// 步边界上的压缩检查口(ADR-0024 4.8 第 3 条);默认不压缩
    private let compactor: any Compacting
    /// 模型名(记进请求配置;nil = 不记)
    private let modelName: String?
    /// 这次运行(运行器的一次 serve,可含多轮)在账上的第一条序号:请求配置按「每个记录文件段的第一次请求」记,
    /// 文件段随运行开、随压缩换,所以早于它或早于最近一次压缩成功的那条配置不算数。nil = 只按「变了、压缩后」记
    private let runFirstSeq: Int?

    public init(
        model: any LanguageModel, tools: any ToolExecuting, sensors: (any Sensing)?, system: String,
        maxSteps: Int = 30, maxCallsPerTurn: Int = 1, context: (any RuntimeContextProviding)? = nil,
        inbox: AgentInbox? = nil, compactor: any Compacting = NoCompaction(), modelName: String? = nil,
        runFirstSeq: Int? = nil, memoryCatalog: (any RuntimeContextProviding)? = nil
    ) {
        self.model = model
        self.tools = tools
        self.sensors = sensors
        self.system = system
        self.maxSteps = max(1, maxSteps)
        self.maxCallsPerTurn = max(1, maxCallsPerTurn)
        self.context = context
        self.inbox = inbox
        self.compactor = compactor
        self.modelName = modelName
        self.runFirstSeq = runFirstSeq
        self.memoryCatalog = memoryCatalog
    }

    /// 一轮:步边界(收插队格 → 压缩检查 → 发请求)→ 执行 → 下一个步边界……
    /// 模型这一步没有再调工具、插队格又是空的,这一轮结束(ADR-0024 4.4 第 3 条);排队格由运行器处理。
    /// 连着 `stuckStepLimit` 步调用都在执行前被拦下,提前以 `stuck` 收口(读进插话后重数),收件口不动。
    /// 步数按这一轮计:插队接着当前这件事数,到上限照常以 `hitStepLimit` 收口,收件口不动;
    /// 最后一步模型已收口、只是插队格里还有话时不算到上限(那批话由运行器另开一轮)。
    /// - Throws: 一律是 `LoopAborted`(日志已配对、带回已入账的部分):打断(`CancellationError`)、
    ///   放行被拒(`GateDenied`)、出错(模型请求出错 reason `modelErrorReason`;执行器抛的其他错误 reason `toolErrorReason`)
    public func run(
        _ conversation: Conversation,
        onEvent: @escaping @Sendable (LoopEvent) async -> Void = { _ in }
    ) async throws -> LoopOutcome {
        var log = conversation
        var lastToolOK = true
        var lastText = ""
        /// 连着几步这一步的调用都没有执行(全被拦下);读进用户插话就从零重数——纠正了方向,给新做法机会
        var refusedSteps = 0
        /// 账上已用过的调用 id:模型(或客户端的兜底)给了重复的就改写,任务卡、步骤全文都按调用 id 对步
        var usedCallIDs = Set(conversation.items.flatMap { item -> [String] in
            if case .assistant(let message) = item { message.calls.map(\.id) } else { [] }
        })
        func record(_ item: ConversationItem, stamp: RequestStamp? = nil) async {
            log.appendUnchecked(.item(item, .append), requestStamp: stamp)
            await onEvent(.appended(log.entries[log.entries.count - 1]))
        }
        /// 发请求前取请求配置(ADR-0024 4.8 第 9 条):每个记录文件段的第一次请求、配置变了、最近一次压缩成功之后,
        /// 各记一条——会话记录的每个文件段里都有它自己引用的那条,删旧段不断链。记忆目录是配置的一部分,目录变了也算配置变了。
        /// 返回引用的序号与配置本身。
        func currentRequest(catalog: String?) async -> (seq: Int, config: RequestConfig) {
            let config = RequestConfig(system: system, tools: tools.specs, model: modelName, memoryCatalog: catalog)
            let segmentFloor = max(runFirstSeq ?? 0, (log.latestSuccessfulCompactionSeq ?? 0) + 1)
            if let latest = log.latestRequest, latest.config == config, latest.seq >= segmentFloor {
                return (latest.seq, config)
            }
            let seq = log.appendUnchecked(.request(config))
            await onEvent(.requestAppended(log.entries[log.entries.count - 1]))
            return (seq, config)
        }
        /// 收插队格:攒下的几句一次全收,按先后各入账一条 user 条目。
        /// 只在步边界调用——上一步的工具结果都已入账,插话不会隔开调用与它的结果。
        func readSteer() async {
            let messages = inbox?.takeSteer() ?? []
            if !messages.isEmpty { refusedSteps = 0 }
            for message in messages {
                let seq = log.append(.user(message.text))
                await onEvent(.inputRead(message, seq: seq))
            }
        }
        /// 同批余下未执行的调用补配对(工单 13);`detail` 默认「已取消:会话被打断」。
        func recordCancelled(_ calls: [ToolCall], after index: Int, detail: String = "已取消:会话被打断") async {
            guard index + 1 < calls.count else { return }
            for call in calls[(index + 1)...] {
                await record(.toolResult(callID: call.id, name: call.name, result: .failure(detail)))
            }
        }

        func checkCancellation() throws {
            do {
                try Task.checkCancellation()
            } catch {
                throw LoopAborted(conversation: log, reason: "打断", underlying: CancellationError())
            }
        }

        /// 压缩检查口:接上交回的账,按序号报新入账的条目(替换条目不进原样投影,按条数比会漏报)。
        /// append 条目照常报 appended;替换条目与留底清单报 compactionAppended,免得被当成新消息上屏、
        /// 或作为普通条目记进会话记录。返回模型视图有没有变——只记了失败警告(开始 + 带原因的结束)不算,
        /// 超长重发时视图没变就不白发。
        func compact(_ reason: CompactionReason, _ envelope: RequestEnvelope) async -> Bool {
            let viewBefore = log.modelViewSeqs
            let compacted = await compactor.compact(log, envelope: envelope, reason: reason)
            let firstNewSeq = log.nextSeq
            log = compacted
            for entry in compacted.entries where entry.seq >= firstNewSeq {
                switch entry.kind {
                case .item(_, .append): await onEvent(.appended(entry))
                case .request: await onEvent(.requestAppended(entry))
                default: await onEvent(.compactionAppended(entry))
                }
            }
            guard log.nextSeq > firstNewSeq else { return false }
            // 账面警告不静默(ADR-0024 4.8):压缩追加了东西之后折一遍,有问题就打调试日志
            if case let issues = log.foldIssues, !issues.isEmpty {
                compactionDebugLog("账面警告:" + issues.map(\.description).joined(separator: ";"))
            }
            return log.modelViewSeqs != viewBefore
        }

        for step in 1...maxSteps {
            try checkCancellation()
            // 步边界(ADR-0024 4.4 第 2 条):收插队格 → 压缩检查 → 发请求;
            // 压缩可能不快,压缩期间到的插话在发请求前再收一次(压缩期间被停止就不再收)
            await readSteer()
            // 状态块每步现画一次(永远新鲜、永远一份),记账与发请求用同一份;经 runtimeContext 沉到请求尾部——
            // 供应商前缀缓存(GLM 隐式自动)按公共前缀匹配,易变内容绝不进 system
            // 记忆目录同样每步现画一次;记账按拼好的整条尾部算
            let ctxText = await context?.render() ?? ""
            let ctx = ctxText.isEmpty ? nil : ctxText
            let catalogText = await memoryCatalog?.render() ?? ""
            let catalog = catalogText.isEmpty ? nil : catalogText
            let envelope = RequestEnvelope(system: system, tools: tools.specs,
                                           runtimeContext: RequestConfig.requestTail(runtimeContext: ctx, memoryCatalog: catalog),
                                           runFirstSeq: runFirstSeq, observes: sensors != nil)
            _ = await compact(.stepBoundary, envelope)
            try checkCancellation()
            await readSteer()
            await onEvent(.thinking(step: step))
            if let sensors { await record(.observation(await sensors.observe())) }

            var reply: AssistantMessage
            var stamp: RequestStamp?
            do {
                /// 拼请求并记下请求戳:条目连同序号取自同一份模型投影,尾部经请求配置拼(状态块 + 记忆目录),复原时逐字相同
                func request() async -> ModelRequest {
                    let current = await currentRequest(catalog: catalog)
                    let projection = log.modelProjection()
                    stamp = RequestStamp(requestSeq: current.seq, sentSeqs: projection.map(\.seq), runtimeContext: ctx)
                    return ModelRequest(system: current.config.system, items: projection.map(\.item),
                                        tools: current.config.tools, runtimeContext: current.config.requestTail(runtimeContext: ctx))
                }
                do {
                    reply = try await ask(await request(), onEvent)
                } catch let overflow as ContextWindowExceeded {
                    // 接口报上下文超长(ADR-0024 4.8 第 3 条):强制压缩一次再重发一次;
                    // 模型视图没变(压不出东西、或摘要在退避中)就不白发,仍超长都落到下面按模型出错收尾
                    guard await compact(.contextOverflow, envelope) else { throw overflow }
                    try Task.checkCancellation()
                    reply = try await ask(await request(), onEvent)
                }
            } catch is CancellationError {
                throw LoopAborted(conversation: log, reason: "打断", underlying: CancellationError())
            } catch {
                throw LoopAborted(conversation: log, reason: LoopAborted.modelErrorReason, underlying: error)
            }
            reply = Self.uniquingCallIDs(reply, used: &usedCallIDs)
            await record(.assistant(reply), stamp: stamp)
            lastText = reply.text
            guard !reply.calls.isEmpty else {
                // 不再调工具,但插队格里还有话:这一轮没完,下一个步边界读它(步数接着数);
                // 已是最后一步就照常收口,那批话由运行器另开一轮
                if step < maxSteps, inbox?.hasSteer == true { continue }
                return LoopOutcome(conversation: log, finalText: reply.text, lastToolOK: lastToolOK, hitStepLimit: false,
                                   stuck: false)
            }

            var blocked = false
            /// 这一步有没有调用真的执行了(结果不是 refused)
            var ranAny = false
            for (index, call) in reply.calls.enumerated() {
                // 协议要求每个调用都有结果;超出单轮上限或前一个失败的,回「未执行」
                guard index < maxCallsPerTurn else {
                    await record(.toolResult(callID: call.id, name: call.name,
                                           result: ToolResult(effect: .refused,
                                                              detail: "未执行:一次只执行一个动作,请根据最新屏幕观察重新决定")))
                    continue
                }
                guard !blocked else {
                    await record(.toolResult(callID: call.id, name: call.name, result: .failure("未执行:前一个动作失败")))
                    continue
                }
                do {
                    try Task.checkCancellation()  // 执行前打断:本调用与同批余下都要配对(工单 13)
                    await onEvent(.executing(step: step, call: call))
                    let result = try await tools.execute(call)
                    await onEvent(.toolFinished(call: call, result: result))
                    await record(.toolResult(callID: call.id, name: call.name, result: result))
                    lastToolOK = result.ok
                    blocked = !result.ok
                    if result.effect != .refused { ranAny = true }
                    // 可打断的工具被取消时以失败结果返回(不抛);真实结果已入账,这里只认取消收尾
                    if Task.isCancelled {
                        await recordCancelled(reply.calls, after: index)
                        throw LoopAborted(conversation: log, reason: "打断", underlying: CancellationError())
                    }
                } catch let denied as GateDenied {
                    await record(.toolResult(callID: call.id, name: call.name,
                                           result: .failure("已取消:放行被拒——\(denied.reason)")))
                    await recordCancelled(reply.calls, after: index)
                    throw LoopAborted(conversation: log, reason: "放行被拒", underlying: denied)
                } catch is CancellationError {
                    // 执行中/执行前被打断(execute 抛出或执行前检查):结果必未入账(已入账路径
                    // 走上面的 LoopAborted 直抛),补配对后交完整日志
                    await record(.toolResult(callID: call.id, name: call.name, result: .failure("已取消:会话被打断")))
                    await recordCancelled(reply.calls, after: index)
                    throw LoopAborted(conversation: log, reason: "打断", underlying: CancellationError())
                } catch let aborted as LoopAborted {
                    throw aborted
                } catch {
                    await record(.toolResult(callID: call.id, name: call.name, result: .failure("出错:\(error.localizedDescription)")))
                    await recordCancelled(reply.calls, after: index, detail: "未执行:前一个动作出错")
                    throw LoopAborted(conversation: log, reason: LoopAborted.toolErrorReason, underlying: error)
                }
            }
            // 原地打转:连着几步调用都被拦下,再跑下去只是换着说法重发,提前收口(账已配对)
            refusedSteps = ranAny ? 0 : refusedSteps + 1
            if refusedSteps >= Self.stuckStepLimit {
                return LoopOutcome(conversation: log, finalText: lastText, lastToolOK: lastToolOK, hitStepLimit: false,
                                   stuck: true)
            }
        }
        return LoopOutcome(conversation: log, finalText: lastText, lastToolOK: lastToolOK, hitStepLimit: true, stuck: false)
    }

    private func ask(_ request: ModelRequest, _ onEvent: @Sendable (LoopEvent) async -> Void) async throws -> AssistantMessage {
        for try await event in model.stream(request) {
            switch event {
            case .textDelta(let text): await onEvent(.textDelta(text))
            case .done(let message): return message
            }
        }
        // 消费方任务被取消时流会静默结束(next() 返回 nil)——那是取消,不是模型的错
        try Task.checkCancellation()
        throw ModelStreamIncomplete()
    }

    /// 这一步的调用 id 与账上已有的(或同一步里前面的)重复:改写成「原 id_序号」,保证一次运行里各不相同
    static func uniquingCallIDs(_ reply: AssistantMessage, used: inout Set<String>) -> AssistantMessage {
        var changed = false
        let calls = reply.calls.map { call -> ToolCall in
            guard used.contains(call.id) else {
                used.insert(call.id)
                return call
            }
            var n = 2
            while used.contains("\(call.id)_\(n)") { n += 1 }
            let id = "\(call.id)_\(n)"
            used.insert(id)
            changed = true
            return ToolCall(id: id, name: call.name, arguments: call.arguments)
        }
        return changed ? AssistantMessage(text: reply.text, calls: calls) : reply
    }
}
