import Foundation

/// 传感器:每轮决策前产出一次新鲜观察(工具执行后屏幕已变,ADR-0010)。
public protocol Sensing: Sendable {
    func observe() async -> Observation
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
    /// 挂钩在步边界上收的口(为什么收;ADR-0028);循环自己走到头的(模型不再调工具、步数用尽)为 nil
    public let boundaryEnding: TurnEnding?
    /// 原地打转是哪一路信号认出来的(ADR-0026 第 8 节);不是原地打转为 nil。这一版只有「连着被拦」一路
    public let stuckReason: StuckReason?
    /// 输出被截断(ADR-0026 4.2):模型的回复到了输出上限,这一轮按「输出被截断」收尾。这一版循环还不产生它
    public let truncated: Bool
    /// 被截断的回复里本来有、因截断不留在账上的工具调用有几条
    public let droppedCalls: Int

    public init(conversation: Conversation, finalText: String, lastToolOK: Bool, hitStepLimit: Bool, stuck: Bool,
                boundaryEnding: TurnEnding? = nil, truncated: Bool = false, droppedCalls: Int = 0) {
        self.conversation = conversation
        self.finalText = finalText
        self.lastToolOK = lastToolOK
        self.hitStepLimit = hitStepLimit
        self.stuck = stuck
        self.boundaryEnding = boundaryEnding
        self.stuckReason = stuck ? boundaryEnding?.cause ?? .refused : nil
        self.truncated = truncated
        self.droppedCalls = droppedCalls
    }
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
    /// 挂钩自己抛了错(ADR-0028):`reason` 写成「挂钩出错:〈挂钩名〉」
    public static let hookErrorReason = "挂钩出错"
}

/// 全仓唯一的 Agent 循环:观察 → 决策 → 执行 → 回喂,直到模型不再调用工具、步数用尽,或原地打转。
/// 循环只留骨架和固定的点:每个点、每种播报都往事件实例 `LoopEvents` 发一次,功能各写成挂钩挂上去(ADR-0028)——
/// 循环是它认识「别人的决定」的唯一方式,循环不认识任何一个挂钩。
/// 门控在执行器装饰里(「调用执行前」排在它之前),模型选择在 `LanguageModel` 实现里。
public struct AgentLoop: Sendable {
    private let model: any LanguageModel
    private let tools: any ToolExecuting
    /// 每步发请求前的屏幕观察;nil = 不观察(主 Agent 只派活、不看屏幕,ADR-0024 第 6 节),这一步不追加观察条目
    private let sensors: (any Sensing)?
    private let system: String
    /// 原地打转的门槛(ADR-0024 4.4 第 8 条):连着这么多步调用都没有执行就提前收口,结局 `stuck`。
    /// 数的人是挂在步边界上的空转识别(`SpinDetection`),不在循环里。
    /// 2026-12-16 起:被拦的调用以前与普通失败一样回喂、照扣一步,模型换问法重发能把 30 步全耗在被拦上
    public static let stuckStepLimit = 3

    /// 一步最多尝试多少次(含第一次):重试几次本该全由「请求出错后」的挂钩定(ADR-0026 4.1 说最多 10 次),
    /// 这里只防「永远说重试」的挂钩把循环卡死——到了就不再问,按模型出错收尾
    public static let attemptCeiling = 100

    /// 循环步数上限(默认 30,2026-11-05 由 5 调大:每步只放一个动作,5 步不够真实任务;
    /// 收口以打断+门控为主,墙只作保险丝)
    private let maxSteps: Int
    /// 一轮最多执行几个调用(默认 1):GUI 动作每一步都应基于最新观察;
    /// 也堵住「同批里先切前台、门控读到的还是旧 app」的检查-执行错位(评审 H1)
    private let maxCallsPerTurn: Int
    /// 本次运行的收件口(ADR-0024 4.4);nil = 不收运行中的新输入
    private let inbox: AgentInbox?
    /// 步边界上的压缩检查口(ADR-0024 4.8 第 3 条);默认不压缩
    private let compactor: any Compacting
    /// 模型名(记进请求配置;nil = 不记)
    private let modelName: String?
    /// 这次运行(运行器的一次 serve,可含多轮)在账上的第一条序号:请求配置按「每个记录文件段的第一次请求」记,
    /// 文件段随运行开、随压缩换,所以早于它或早于最近一次压缩成功的那条配置不算数。nil = 只按「变了、压缩后」记
    private let runFirstSeq: Int?
    /// 循环唯一认的事件实例(ADR-0028)
    private let events: LoopEvents

    /// - Parameter events: 事件实例。不传 = 循环自己建一个、只挂内置挂钩(单独跑循环、测试用);
    ///   传了就由传的人按顺序注册好:会话记录最先,然后状态块、记忆目录、空转识别(ADR-0028 第 6 节)
    public init(
        model: any LanguageModel, tools: any ToolExecuting, sensors: (any Sensing)?, system: String,
        maxSteps: Int = 30, maxCallsPerTurn: Int = 1, inbox: AgentInbox? = nil, compactor: any Compacting = NoCompaction(),
        modelName: String? = nil, runFirstSeq: Int? = nil, events: LoopEvents? = nil
    ) {
        self.model = model
        self.tools = tools
        self.sensors = sensors
        self.system = system
        self.maxSteps = max(1, maxSteps)
        self.maxCallsPerTurn = max(1, maxCallsPerTurn)
        self.inbox = inbox
        self.compactor = compactor
        self.modelName = modelName
        self.runFirstSeq = runFirstSeq
        if let events {
            self.events = events
        } else {
            let own = LoopEvents()
            SpinDetection(own)
            self.events = own
        }
    }

    /// 一步里用的内部信号:「请求出错后」的挂钩说重试(ADR-0026 4.1),从压缩检查起重来
    private struct RetryStep: Error {
        let delay: Duration
    }

    /// 挂钩改回复改出了边(只能减不能加),按挂钩出错算(ADR-0028 第 4 节)
    private struct ReplyEditRejected: Error {
        let detail: String
    }

    private enum StepEnd {
        /// 这一步做完了,接着走下一步
        case next
        /// 这一轮到此为止
        case turn(LoopOutcome)
    }

    /// 一轮:步边界(收插队格 → 挂钩 → 压缩检查 → 发请求)→ 执行 → 下一个步边界……
    /// 模型这一步没有再调工具、插队格又是空的,这一轮结束(ADR-0024 4.4 第 3 条);排队格由运行器处理。
    /// 连着 `stuckStepLimit` 步调用都被拦下,空转识别在步边界上提前收口(读进插话后重数),收件口不动。
    /// 步数按这一轮计:插队接着当前这件事数,到上限照常以 `hitStepLimit` 收口,收件口不动;
    /// 最后一步模型已收口、只是插队格里还有话时不算到上限(那批话由运行器另开一轮)。
    /// - Parameter opening: 这一轮开头的输入,由循环入账(ADR-0028):运行器不自己入账,「用户的话进来时」只有一条路
    /// - Throws: 一律是 `LoopAborted`(日志已配对、带回已入账的部分):打断(`CancellationError`)、
    ///   放行被拒(`GateDenied`)、出错(模型请求出错 reason `modelErrorReason`;执行器抛的其他错误 reason `toolErrorReason`;
    ///   挂钩抛错 reason「挂钩出错:〈挂钩名〉」)
    public func run(_ conversation: Conversation, opening: [OpeningInput] = []) async throws -> LoopOutcome {
        let events = self.events
        var log = conversation
        var lastToolOK = true
        var lastText = ""
        /// 上一个步边界之后入账的调用与结果:下一个步边界交给挂钩(这一轮的第一步为 nil)
        var lastOutcomes: [CallOutcome]?
        /// 账上已用过的调用 id:模型(或客户端的兜底)给了重复的就改写,任务卡、步骤全文都按调用 id 对步
        var usedCallIDs = Set(conversation.items.flatMap { item -> [String] in
            if case .assistant(let message) = item { message.calls.map(\.id) } else { [] }
        })

        /// 这一步的请求尾部,分两种记法(ADR-0028 第 4 节):每步都会变的记在请求戳里,不常变的记进请求配置
        struct StepTail {
            var perStep: [String] = []
            var steady: [String] = []

            init(_ addition: TailAddition) {
                perStep = addition.perStep.filter { !$0.isEmpty }
                steady = addition.steady.filter { !$0.isEmpty }
            }

            /// 记进请求戳的那一段
            var stamped: String? { perStep.isEmpty ? nil : perStep.joined(separator: "\n") }
            /// 记进请求配置的:记忆目录那一段(原有的字段),与排在它后面的
            var catalog: String? { steady.first }
            var steadyTail: String? { steady.count > 1 ? steady.dropFirst().joined(separator: "\n") : nil }
            /// 发出去的整条尾部:每步都会变的在前、不常变的在后,中间换行。与按账复原的拼法(`RequestConfig.requestTail`)同一回事
            var text: String? {
                let parts = [stamped, steady.isEmpty ? nil : steady.joined(separator: "\n")].compactMap { $0 }
                return parts.isEmpty ? nil : parts.joined(separator: "\n")
            }
        }

        /// 入账:追加到账上,再播报。接播报的人抛了错也往外传(按挂钩出错收尾)
        func record(_ item: ConversationItem, stamp: RequestStamp? = nil, hook: String? = nil) async throws {
            log.appendUnchecked(.item(item, .append), requestStamp: stamp, hook: hook)
            try await events.emit(Appended(entry: log.entries[log.entries.count - 1]))
        }

        /// 挂钩追加的条目(只许是用户角色的话,带是哪个挂钩加的)
        func recordAdded(_ added: AddedEntries) async throws {
            for entry in added.entries { try await record(.user(entry.text), hook: entry.hook) }
        }

        /// 中止时补配对:账照记,播报出错不再往外传(不让它盖掉原来的错)
        func pair(_ result: ToolResult, for call: ToolCall) async {
            log.appendUnchecked(.item(.toolResult(callID: call.id, name: call.name, result: result), .append))
            try? await events.emit(Appended(entry: log.entries[log.entries.count - 1]))
        }

        /// 这些调用里账上还没有结果的
        func open(_ calls: [ToolCall]) -> [ToolCall] {
            let answered = Set(log.items.compactMap { if case .toolResult(let id, _, _) = $0 { id } else { nil } })
            return calls.filter { !answered.contains($0.id) }
        }

        /// 出错收尾时补配对(工单 13):账上还没有结果的调用各补一条。已经有的不补——结果入了账、
        /// 只是接播报的人出的错,再补就一个调用两条结果
        func pairOpen(_ calls: [ToolCall], detail: (ToolCall) -> String) async {
            for call in open(calls) {
                await pair(.failure(detail(call)), for: call)
            }
        }

        /// 整本账上还没有结果的调用(这一轮回复入了账、还没逐个执行就出了错)
        func openCalls() -> [ToolCall] {
            let every: [ToolCall] = log.items.flatMap { item -> [ToolCall] in
                if case .assistant(let message) = item { return message.calls }
                return []
            }
            return open(every)
        }

        /// 发请求前取请求配置(ADR-0024 4.8 第 9 条):每个记录文件段的第一次请求、配置变了、最近一次压缩成功之后,
        /// 各记一条——会话记录的每个文件段里都有它自己引用的那条,删旧段不断链。
        /// 记忆目录、挂钩加的不常变的话、控制项都是配置的一部分,变了也算配置变了。返回引用的序号与配置本身。
        func currentRequest(tail: StepTail, specs: [ToolSpec], controls: RequestControls) async throws -> (seq: Int, config: RequestConfig) {
            let config = RequestConfig(system: system, tools: specs, model: modelName, memoryCatalog: tail.catalog,
                                       steadyTail: tail.steadyTail, controls: controls)
            let segmentFloor = max(runFirstSeq ?? 0, (log.latestSuccessfulCompactionSeq ?? 0) + 1)
            if let latest = log.latestRequest, latest.config == config, latest.seq >= segmentFloor {
                return (latest.seq, config)
            }
            let seq = log.appendUnchecked(.request(config))
            try await events.emit(RequestAppended(entry: log.entries[log.entries.count - 1]))
            return (seq, config)
        }

        /// 收插队格:攒下的几句一次全收,按先后各入账一条 user 条目,每条先问「用户的话进来时」。
        /// 只在步边界调用——上一步的工具结果都已入账,插话不会隔开调用与它的结果。
        func readSteer() async throws {
            for message in inbox?.takeSteer() ?? [] {
                let seq = log.nextSeq
                let added = try await events.emit(InputDidArrive(text: message.text, id: message.id, seq: seq, opening: false))
                log.append(.user(message.text))
                try await events.emit(InputRead(message, seq: seq))
                try await recordAdded(added)
            }
        }

        /// 一轮开头的输入入账。不播报「读进输入」:它不是从插队格读走的
        func admit(_ input: OpeningInput) async throws {
            let added = try await events.emit(InputDidArrive(text: input.text, id: input.id, seq: log.nextSeq, opening: true))
            log.append(.user(input.text))
            try await recordAdded(added)
        }

        func checkCancellation() throws {
            do {
                try Task.checkCancellation()
            } catch {
                throw LoopAborted(conversation: log, reason: "打断", underlying: CancellationError())
            }
        }

        /// 压缩检查口:接上交回的账,按序号报新入账的条目(替换条目不进原样投影,按条数比会漏报)。
        /// append 条目照常报 Appended;替换条目与留底清单报 CompactionAppended,免得被当成新消息上屏、
        /// 或作为普通条目记进会话记录。返回模型视图有没有变——只记了失败警告(开始 + 带原因的结束)不算,
        /// 超长重发时视图没变就不白发。
        func compact(_ reason: CompactionReason, _ envelope: RequestEnvelope) async throws -> Bool {
            let viewBefore = log.modelViewSeqs
            let compacted = await compactor.compact(log, envelope: envelope, reason: reason)
            let firstNewSeq = log.nextSeq
            log = compacted
            for entry in compacted.entries where entry.seq >= firstNewSeq {
                switch entry.kind {
                case .item(_, .append): try await events.emit(Appended(entry: entry))
                case .request: try await events.emit(RequestAppended(entry: entry))
                default: try await events.emit(CompactionAppended(entry: entry))
                }
            }
            guard log.nextSeq > firstNewSeq else { return false }
            // 账面警告不静默(ADR-0024 4.8):压缩追加了东西之后折一遍,有问题就打调试日志
            if case let issues = log.foldIssues, !issues.isEmpty {
                compactionDebugLog("账面警告:" + issues.map(\.description).joined(separator: ";"))
            }
            return log.modelViewSeqs != viewBefore
        }

        /// 拼一次请求:问「请求发出前」拿控制项,记下请求配置与请求戳。条目连同序号取自同一份模型投影,
        /// 尾部经请求配置拼(每步都会变的 + 不常变的),复原时逐字相同
        func request(step number: Int, tail: StepTail, specs: [ToolSpec]) async throws -> (ModelRequest, RequestStamp) {
            let projection = log.modelProjection()
            let items = projection.map(\.item)
            let asked = RequestWillSend(step: number, request: ModelRequest(system: system, items: items, tools: specs, runtimeContext: tail.text),
                                       controls: RequestControls())
            let controls = try await events.emit(asked)
            let current = try await currentRequest(tail: tail, specs: specs, controls: controls)
            let stamp = RequestStamp(requestSeq: current.seq, sentSeqs: projection.map(\.seq), runtimeContext: tail.stamped)
            let sent = ModelRequest(system: current.config.system, items: items, tools: current.config.tools,
                                    runtimeContext: current.config.requestTail(runtimeContext: tail.stamped), controls: controls)
            return (sent, stamp)
        }

        func ask(_ request: ModelRequest) async throws -> AssistantMessage {
            for try await event in model.stream(request) {
                switch event {
                case .textDelta(let text): try await events.emit(TextDelta(text))
                // 用量与结束原因这一批只透传:挂到账上、按截断收尾是下一批的事(ADR-0026 第 10 节批次甲)
                case .usage, .finished: break
                case .done(let message): return message
                }
            }
            // 消费方任务被取消时流会静默结束(next() 返回 nil)——那是取消,不是模型的错
            try Task.checkCancellation()
            throw ModelStreamIncomplete()
        }

        /// 一步:步边界只过一次(挂钩 → 收插队格 → 追加条目 → 拼请求尾部),然后一次或多次尝试:
        /// 压缩检查 → 再收一次插队 → 取观察 → 发请求 → 入账 → 执行调用。
        /// - Parameter wrapUp: 收尾那一问(ADR-0026 第 6 节)要往请求尾部加的话;nil = 寻常的一步。
        ///   收尾那一步不读插队格、不带工具;步边界照常问(要尾部的话),但不认收口。
        func step(_ number: Int, wrapUp: TailAddition?) async throws -> StepEnd {
            // 步边界(ADR-0024 4.4 第 2 条):挂钩 → 收插队格 → 压缩检查 → 发请求。
            // 先问挂钩再收插队格:收了口就不收了,格子里的留给运行器挪去排队;没收口,读进的插话排在挂钩追加的条目前面。
            // 压缩可能不快,压缩期间到的插话在发请求前再收一次(压缩期间被停止就不再收)
            let wrapping = wrapUp != nil
            let boundary = try await events.emit(StepBoundary(step: number, stepLimit: maxSteps, previous: lastOutcomes,
                                                              hasSteer: !wrapping && inbox?.hasSteer == true))
            if !wrapping, let ending = boundary.ending {
                return .turn(LoopOutcome(conversation: log, finalText: lastText, lastToolOK: lastToolOK, hitStepLimit: false,
                                         stuck: ending.stuck, boundaryEnding: ending))
            }
            if !wrapping { try await readSteer() }
            try await recordAdded(boundary.added)
            let tail = StepTail(boundary.tail.merging(wrapUp ?? .noOpinion))
            let specs = wrapping ? [] : tools.specs
            let envelope = RequestEnvelope(system: system, tools: specs, runtimeContext: tail.text,
                                           runFirstSeq: runFirstSeq, observes: sensors != nil)

            /// 一次尝试。重试不再问步边界:收口、追加条目、尾部加话一步只算一次,空转识别也不会把上一步重数一遍
            func attempt(_ tryNumber: Int) async throws -> StepEnd {
                if try await events.emit(CompactionWillRun(step: number, envelope: envelope)) != .skipCompaction {
                    _ = try await compact(.stepBoundary, envelope)
                }
                try checkCancellation()
                if !wrapping { try await readSteer() }
                // 「思考中」照旧在取观察之前发:界面一进这一步就知道在想了。ADR 第 3 节的示意把它画在取观察之后,
                // 那会让界面晚一拍(等截完屏);这里不改顺序
                try await events.emit(Thinking(step: number))
                if let sensors {
                    // 传感器负责取,「取观察之后」的挂钩负责改
                    let taken = ObservationWillRecord(step: number, observation: await sensors.observe())
                    try await record(.observation(taken.amended(by: try await events.emit(taken)).observation))
                }

                var reply: AssistantMessage
                var stamp: RequestStamp
                /// 强制压缩后重发过了:再超长就不重发了
                var resent = false
                do {
                    do {
                        let (sent, sentStamp) = try await request(step: number, tail: tail, specs: specs)
                        stamp = sentStamp
                        reply = try await ask(sent)
                    } catch let overflow as ContextWindowExceeded {
                        // 接口报上下文超长(ADR-0024 4.8 第 3 条):强制压缩一次再重发一次(强制压缩不问「压缩之前」);
                        // 模型视图没变(压不出东西、或摘要在退避中)就不白发,重发仍超长也不再来——都按模型出错收尾。
                        // 上下文超长不算「请求出错后」,不问重试(ADR-0026 4.1)
                        guard !resent, try await compact(.contextOverflow, envelope) else {
                            throw LoopAborted(conversation: log, reason: LoopAborted.modelErrorReason, underlying: overflow)
                        }
                        try Task.checkCancellation()
                        resent = true
                        let (sent, sentStamp) = try await request(step: number, tail: tail, specs: specs)
                        stamp = sentStamp
                        reply = try await ask(sent)
                    }
                } catch let aborted as LoopAborted {
                    throw aborted
                } catch let failure as LoopHookFailure {
                    // 挂钩出错就是挂钩出错(ADR-0028 第 4 节):请求这条路上「请求发出前」的挂钩、「文字增量」
                    // 「请求配置入账」的接的人抛的错,不算请求出错,不问重试;交给外层按挂钩出错收尾
                    throw failure
                } catch is CancellationError {
                    throw LoopAborted(conversation: log, reason: "打断", underlying: CancellationError())
                } catch {
                    // 请求出错后(ADR-0026 4.1;强制压缩后重发的那次出错也走这里):挂钩说重试就重来
                    // (从压缩检查起,照常重取观察);都没意见、或明确放弃,按模型出错收尾。
                    // 试到保险上限就不问了:防「永远说重试」的挂钩把循环卡死
                    guard tryNumber < Self.attemptCeiling else {
                        throw LoopAborted(conversation: log, reason: LoopAborted.modelErrorReason, underlying: error)
                    }
                    let decision = try await events.emit(RequestDidFail(step: number, attempt: tryNumber, error: error))
                    if decision.decided, let delay = decision.delay { throw RetryStep(delay: delay) }
                    throw LoopAborted(conversation: log, reason: LoopAborted.modelErrorReason, underlying: error)
                }
                // 收尾那一问不带工具:模型回了调用也不留——留着没有结果,下一轮请求就带着「有调用、没结果」的历史
                reply = wrapping ? AssistantMessage(text: reply.text) : Self.uniquingCallIDs(reply, used: &usedCallIDs)
                let willRecord = ReplyWillRecord(step: number, reply: reply, wrapUp: wrapping)
                let edit = try await events.emit(willRecord)
                // 只能减不能加:改完循环校验,不过按挂钩出错算
                guard edit.validates(against: reply) else {
                    throw LoopHookFailure(hook: edit.hook ?? ReplyWillRecord.name, event: ReplyWillRecord.name,
                                          underlying: ReplyEditRejected(detail: "回复只能减不能加:留下的调用得是原回复里的一段,文字得是原文删出来的"))
                }
                reply = willRecord.amended(by: edit).reply
                try await record(.assistant(reply), stamp: stamp)
                lastText = reply.text
                lastOutcomes = []
                if reply.calls.isEmpty {
                    // 不再调工具,但插队格里还有话:这一轮没完,下一个步边界读它(步数接着数);
                    // 已是最后一步就照常收口,那批话由运行器另开一轮
                    if !wrapping, number < maxSteps, inbox?.hasSteer == true { return .next }
                    return .turn(LoopOutcome(conversation: log, finalText: reply.text, lastToolOK: lastToolOK, hitStepLimit: false, stuck: false))
                }

                // 调用编排:前面挂钩定下的后面不再改,都没说的按「执行(单独)」
                let plan = try await events.emit(PlanCalls(step: number, calls: reply.calls))
                var blocked = false
                var outcomes: [CallOutcome] = []
                outcomes.reserveCapacity(reply.calls.count)
                for (index, call) in reply.calls.enumerated() {
                    // 协议要求每个调用都有结果;超出单轮上限、前一个失败的、编排说不执行的,各回一条结果
                    let skipped: ToolResult?
                    if index >= maxCallsPerTurn {
                        skipped = ToolResult(effect: .refused,
                                             detail: "未执行:一次只执行一个动作,请根据最新屏幕观察重新决定")
                    } else if blocked {
                        skipped = .failure("未执行:前一个动作失败")
                    } else if case .skip(let result)? = plan.verdicts[index] {
                        skipped = result
                    } else {
                        skipped = nil
                    }
                    if let skipped {
                        try await record(.toolResult(callID: call.id, name: call.name, result: skipped))
                        outcomes.append(CallOutcome(call: call, result: skipped, delivered: false))
                        continue
                    }
                    /// 这个调用的动作做没做(执行器返回过):做过之后出的错,配对时如实写「已执行,结果没入账」
                    var executed = false
                    do {
                        let verdict = try await events.emit(CallWillExecute(step: number, index: index, call: call))
                        if let refused = verdict.result {
                            try await record(.toolResult(callID: call.id, name: call.name, result: refused))
                            outcomes.append(CallOutcome(call: call, result: refused, delivered: false))
                            continue
                        }
                        try Task.checkCancellation()  // 执行前打断:本调用与同批余下都要配对(工单 13)
                        try await events.emit(Executing(step: number, call: call))
                        let came = ResultWillRecord(step: number, call: call, result: try await tools.execute(call))
                        executed = true  // 从这里起动作已经做了:再出错,配对的文字不能写「未执行」
                        let result = came.amended(by: try await events.emit(came)).result
                        try await events.emit(ToolFinished(call: call, result: result))
                        try await record(.toolResult(callID: call.id, name: call.name, result: result))
                        outcomes.append(CallOutcome(call: call, result: result, delivered: true))
                        lastToolOK = result.ok
                        blocked = !result.ok
                        // 可打断的工具被取消时以失败结果返回(不抛);真实结果已入账,这里只认取消收尾
                        if Task.isCancelled {
                            await pairOpen(reply.calls) { _ in "已取消:会话被打断" }
                            throw LoopAborted(conversation: log, reason: "打断", underlying: CancellationError())
                        }
                    } catch let denied as GateDenied {
                        await pairOpen(reply.calls) { $0.id == call.id ? "已取消:放行被拒——\(denied.reason)" : "已取消:会话被打断" }
                        throw LoopAborted(conversation: log, reason: "放行被拒", underlying: denied)
                    } catch is CancellationError {
                        // 执行中/执行前被打断(execute 抛出或执行前检查):补配对后交完整日志
                        await pairOpen(reply.calls) { other in
                            other.id == call.id && executed ? "已执行,结果没入账:会话被打断" : "已取消:会话被打断"
                        }
                        throw LoopAborted(conversation: log, reason: "打断", underlying: CancellationError())
                    } catch let failure as LoopHookFailure {
                        // 挂钩出错(ADR-0028):这一轮照出错收尾,账照样配齐,原因里写明是哪个挂钩
                        await pairOpen(reply.calls) { other in
                            guard other.id == call.id else { return "未执行:前一个动作出错" }
                            return executed ? "已执行,结果没入账:挂钩出错:\(failure.hook)" : "未执行:挂钩出错:\(failure.hook)"
                        }
                        throw LoopAborted(conversation: log, reason: "\(LoopAborted.hookErrorReason):\(failure.hook)",
                                          underlying: failure.underlying)
                    } catch let aborted as LoopAborted {
                        throw aborted
                    } catch {
                        await pairOpen(reply.calls) { $0.id == call.id ? "出错:\(error.localizedDescription)" : "未执行:前一个动作出错" }
                        throw LoopAborted(conversation: log, reason: LoopAborted.toolErrorReason, underlying: error)
                    }
                }
                lastOutcomes = outcomes
                return .next
            }

            var tries = 0
            while true {
                tries += 1
                do {
                    return try await attempt(tries)
                } catch let retry as RetryStep {
                    // 等一等(等待能被停止打断),再从压缩检查起重来
                    try await Task.sleep(for: retry.delay)
                }
            }
        }

        do {
            try await events.emit(RunDidStart(stepLimit: maxSteps))
            for input in opening { try await admit(input) }

            var ended: LoopOutcome?
            var lastStep = 0
            steps: for number in 1...maxSteps {
                try checkCancellation()
                lastStep = number
                if case .turn(let outcome) = try await step(number, wrapUp: nil) {
                    ended = outcome
                    break steps
                }
            }
            if ended == nil {
                // 步数用尽:步边界上的收口仍算数(挪进挂钩之前,连着被拦的数在最后一步的末尾就数完了,先于到墙的结论)。
                // 只问这一次,不收插队格、不发请求——格里的留给运行器挪去排队
                let closing = try await events.emit(StepBoundary(step: maxSteps, stepLimit: maxSteps, previous: lastOutcomes,
                                                                 hasSteer: inbox?.hasSteer == true, last: true))
                try await recordAdded(closing.added)
                if let ending = closing.ending {
                    ended = LoopOutcome(conversation: log, finalText: lastText, lastToolOK: lastToolOK, hitStepLimit: false,
                                        stuck: ending.stuck, boundaryEnding: ending)
                }
            }
            let done = ended ?? LoopOutcome(conversation: log, finalText: lastText, lastToolOK: lastToolOK,
                                            hitStepLimit: true, stuck: false)
            let reason: TurnEndReason
            if let ending = done.boundaryEnding {
                reason = ending.stuck ? .stuck : .hook
            } else {
                reason = done.hitStepLimit ? .stepLimit : .modelDone
            }

            // 一轮收尾(ADR-0026 第 6 节):挂钩能再发一次请求,一轮里循环只答应一次。
            // 收尾那一步不算进步数;收尾请求自己出错就退回原来的结局,不因收尾而改变
            let closing = try await events.emit(TurnWillEnd(reason: reason, step: lastStep))
            try await recordAdded(closing.added)
            var outcome = LoopOutcome(conversation: log, finalText: done.finalText, lastToolOK: done.lastToolOK,
                                      hitStepLimit: done.hitStepLimit, stuck: done.stuck, boundaryEnding: done.boundaryEnding)
            if let again = closing.again {
                do {
                    // 上一个步边界之后没有执行过调用:收尾那一步的步边界拿到的是空的(空转识别不重数上一批)
                    lastOutcomes = []
                    if case .turn(let closed) = try await step(maxSteps + 1, wrapUp: again) {
                        outcome = LoopOutcome(conversation: closed.conversation, finalText: closed.finalText,
                                              lastToolOK: done.lastToolOK, hitStepLimit: done.hitStepLimit, stuck: done.stuck,
                                              boundaryEnding: done.boundaryEnding)
                    }
                } catch let aborted as LoopAborted where aborted.reason == LoopAborted.modelErrorReason {
                }
            }
            try await events.emit(TurnDidEnd(outcome: outcome))
            try await events.emit(RunDidEnd(outcome: outcome, failure: nil))
            return outcome
        } catch {
            // 兜底配对:出错的地方在逐个执行之前(调用编排的挂钩出错、接回复入账播报的人出错)时,
            // 回复里的调用还没有结果——各补一条,交出去的账不留「有调用、没结果」
            let reason = Self.aborted(error, log: log).reason
            await pairOpen(openCalls()) { _ in reason == "打断" ? "已取消:会话被打断" : "未执行:\(reason)" }
            let aborted = Self.aborted(error, log: log)
            // 运行结束照发(做完、到墙、被打断、出错都算);已经在出错了,这里的错不再往外传
            try? await events.emit(RunDidEnd(outcome: nil, failure: LoopRunFailure(reason: aborted.reason, error: aborted.underlying)))
            throw aborted
        }
    }

    /// 一步里抛出来的错整理成交付形态:已经整理过的、打断、挂钩出错各有各的原因,其余按模型出错
    private static func aborted(_ error: any Error, log: Conversation) -> LoopAborted {
        if let aborted = error as? LoopAborted { return aborted }
        if error is CancellationError { return LoopAborted(conversation: log, reason: "打断", underlying: error) }
        if let failure = error as? LoopHookFailure {
            return LoopAborted(conversation: log, reason: "\(LoopAborted.hookErrorReason):\(failure.hook)", underlying: failure.underlying)
        }
        return LoopAborted(conversation: log, reason: LoopAborted.modelErrorReason, underlying: error)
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
