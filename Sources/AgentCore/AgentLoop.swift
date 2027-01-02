import Foundation
import SessionCore

/// 传感器:每轮决策前产出一次新鲜观察(工具执行后屏幕已变,ADR-0010)。
public protocol Sensing: Sendable {
    /// 这一步要不要采:按需看屏幕的在第一次用到屏幕之前答 false(这一步不追加观察)
    func isDue() async -> Bool
    func observe() async -> Observation
}

extension Sensing {
    public func isDue() async -> Bool { true }
}

/// 一次循环的结局。
public struct LoopOutcome: Sendable, Equatable {
    /// 切换期间保留(ADR-0033 第 11.8 节):新循环不再维护账,给模型的历史从会话日志折出来。这个字段只是把运行开始时
    /// 传进来的那本旧账原样带回,给还没改写的调用方(运行器、记录器)编译得过;戊块改写运行器时删。
    public var conversation: Conversation
    /// 收口文本(步数用尽时为最后一条回复的文本)
    public let finalText: String
    /// 最后一个工具是否成功(无工具 = true)
    public let lastToolOK: Bool
    /// 是否因步数上限被强制收口
    public let hitStepLimit: Bool
    /// 是否因原地打转提前收口:连着 `AgentLoop.stuckStepLimit` 步,这一步的调用都在执行前被拦下(效果 refused),
    /// 或空转识别的另两路信号到了数(ADR-0026 第 8 节)
    public let stuck: Bool
    /// 挂钩在步边界上收的口(为什么收;ADR-0028);循环自己走到头的(模型不再调工具、步数用尽)为 nil
    public let boundaryEnding: TurnEnding?
    /// 原地打转是哪一路信号认出来的(ADR-0026 第 8 节):连着被拦、同参数重复、连续失败;不是原地打转为 nil
    public let stuckReason: StuckReason?
    /// 输出被截断(ADR-0026 4.2):模型的回复到了输出上限,这一轮按「输出被截断」收尾,已写的内容照常入账
    public let truncated: Bool
    /// 被截断的回复里本来有、因截断不留在日志里的工具调用有几条
    public let droppedCalls: Int
    /// 这次运行里各条回复的用量合计(ADR-0026 第 3 节);一次都没回报过为 nil
    public let usage: TokenUsage?
    /// 这一轮的轮号
    public let turn: Int
    /// 最后走到的一步(收尾那一问不算步数;步数用尽后只问了最后一次步边界,仍是它)
    public let lastStep: Int

    public init(conversation: Conversation = Conversation(), finalText: String, lastToolOK: Bool, hitStepLimit: Bool, stuck: Bool,
                boundaryEnding: TurnEnding? = nil, truncated: Bool = false, droppedCalls: Int = 0,
                usage: TokenUsage? = nil, turn: Int = 0, lastStep: Int = 0) {
        self.conversation = conversation
        self.finalText = finalText
        self.lastToolOK = lastToolOK
        self.hitStepLimit = hitStepLimit
        self.stuck = stuck
        self.boundaryEnding = boundaryEnding
        self.stuckReason = stuck ? boundaryEnding?.cause ?? .refused : nil
        self.truncated = truncated
        self.droppedCalls = droppedCalls
        self.usage = usage
        self.turn = turn
        self.lastStep = lastStep
    }
}

/// 中止(打断 / 拒绝放行)的交付形态(工单 13):日志已配对(每个调用都有结果,
/// 未执行的补「已取消:原因」),随错误完整交出;`underlying` 保留原语义供分流
/// (CancellationError = 打断归 idle,GateDenied = 已取消播报)。
public struct LoopAborted: Error {
    /// 切换期间保留(同 `LoopOutcome.conversation`):旧账原样带回,新循环不维护它。
    public var conversation: Conversation
    public let reason: String
    public let underlying: Error

    public init(conversation: Conversation = Conversation(), reason: String, underlying: Error) {
        self.conversation = conversation
        self.reason = reason
        self.underlying = underlying
    }

    /// 模型请求出错(这一问没有回复入账)
    public static let modelErrorReason = "模型出错"
    /// 执行器抛出放行被拒、取消以外的错误(这个调用与同批余下已配对)
    public static let toolErrorReason = "工具出错"
    /// 挂钩自己抛了错(ADR-0028):`reason` 写成「挂钩出错:〈挂钩名〉」
    public static let hookErrorReason = "挂钩出错"
    /// 被打断
    public static let interruptedReason = "打断"
    /// 放行被拒
    public static let deniedReason = "放行被拒"
}

/// 全仓唯一的 Agent 循环:观察 → 决策 → 执行 → 回喂,直到模型不再调用工具、步数用尽、原地打转,或输出被截断。
/// 循环只留骨架和固定的点:每个点、每种播报都往事件实例 `LoopEvents` 发一次,功能各写成挂钩挂上去(ADR-0028)——
/// 循环是它认识「别人的决定」的唯一方式,循环不认识任何一个挂钩。
/// 门控在执行器装饰里(「调用执行前」排在它之前),模型选择在 `LanguageModel` 实现里。
///
/// 循环做的每件事都记进一场会话的事件日志(ADR-0033 第 11.3 节的对照):轮与步的边界、用户的话、观察、系统提示词、
/// 请求头与请求尾部、回复与失败的尝试、调用与结果都是追加事件;给模型的历史由 `deriveMessages()` 折出来
/// (`SessionRequestAssembly` 映射进 `ModelRequest`),压缩也只在日志上追加。
public struct AgentLoop: Sendable {
    private let model: any LanguageModel
    private let tools: any ToolExecuting
    /// 每步发请求前的屏幕观察;nil = 不观察(profile 不看屏幕),这一步不追加观察。按需看的在 `Sensing.isDue` 里答
    private let sensors: (any Sensing)?
    /// 系统提示词的各段;发出去的是日志面上开头那条,变了的段怎么进日志见 `SystemPromptAdmission`
    private let systemParts: [SystemPromptPart]
    /// 落盘会把文本变成什么样(抹密钥):重读回来的系统提示词靠它认出来
    private let persistedText: @Sendable (String) -> String
    /// 原地打转的门槛(ADR-0024 4.4 第 8 条):连着这么多步调用都没有执行就提前收口,结局 `stuck`。
    /// 数的人是挂在步边界上的空转识别(`SpinDetection`),不在循环里。
    /// 2026-12-16 起:被拦的调用以前与普通失败一样回喂、照扣一步,模型换问法重发能把 30 步全耗在被拦上
    public static let stuckStepLimit = 3

    /// 一步最多尝试多少次(含第一次):重试几次本该全由「请求出错后」的挂钩定(ADR-0026 4.1 说最多 10 次),
    /// 这里只防「永远说重试」的挂钩把循环卡死——到了就不再问,按模型出错收尾
    public static let attemptCeiling = 100

    /// 循环步数上限;nil = 不设(默认):模型不再调工具才结束,上下文长了靠压缩接着跑,卡住的由空转识别、打断与门控收口。
    /// 产品里两类 Agent 都不传;只有基准(`AgentBench`)与测试传值,到了按 `hitStepLimit` 收口
    private let maxSteps: Int?
    /// 一步里最多几个调用同时跑(ADR-0026 第 7 节):工具声明了能同时跑的、与同组的一起跑,超出排队
    public static let concurrentCallLimit = 10
    /// 这次运行的收件口(命令外壳,归会话长住;ADR-0033 第 11.2 节):运行中从它的 next-step 格读插队。
    /// nil = 不收运行中的新输入
    private let inbox: SessionCore.AgentInbox?
    /// 步边界上的压缩检查口(ADR-0024 4.8 第 3 条);默认不压缩
    private let compactor: any Compacting
    /// 模型名(记进请求头与回复的来源;nil = 没给)
    private let modelName: String?
    /// 提供方名(记进请求头、回复的来源与压缩记录)
    private let providerName: String
    /// 三个检查点位置(DSH 的 fail-closed:排不出去就不发请求、不执行工具);nil = 不设(单独跑循环、测试)
    private let checkpointPolicy: SessionCheckpointPolicy?
    /// 观察与工具结果带图时,字节存这里、日志里只记名字
    private let images: any SessionImageStoring
    /// 循环唯一认的事件实例(ADR-0028)
    private let events: LoopEvents

    /// 模型名没给时记进日志的占位:请求头的提供方与模型不能是空的。
    public static let unspecifiedModel = "unspecified"
    /// 只给一整段系统提示词(`system:`)时这一段的名字
    public static let systemPromptPartName = "系统提示词正文"

    /// - Parameters:
    ///   - session: 不在这里传;每次 `run(_:opening:)` 给一场会话。
    ///   - systemParts: 系统提示词的各段,依次直接相接;空文本的段当作没有。
    ///   - persistedText: 会话落盘用的抹除器(`AgentSessions.redacted`);不落盘的照默认原样。
    ///   - events: 事件实例。不传 = 循环自己建一个、只挂内置挂钩(单独跑循环、测试用);
    ///     传了就由传的人按顺序注册好:然后是挂在点上的(请求尾部的状态块、重试策略、收尾一问、空转识别、一步多调用的规则)
    public init(
        model: any LanguageModel, tools: any ToolExecuting, sensors: (any Sensing)?, systemParts: [SystemPromptPart],
        maxSteps: Int? = nil, inbox: SessionCore.AgentInbox? = nil, compactor: any Compacting = NoCompaction(),
        modelName: String? = nil, providerName: String = "vela", checkpointPolicy: SessionCheckpointPolicy? = nil,
        images: any SessionImageStoring = NoSessionImages(), events: LoopEvents? = nil,
        persistedText: @escaping @Sendable (String) -> String = { $0 }
    ) {
        self.model = model
        self.tools = tools
        self.sensors = sensors
        self.systemParts = systemParts
        self.persistedText = persistedText
        self.maxSteps = maxSteps.map { max(1, $0) }
        self.inbox = inbox
        self.compactor = compactor
        self.modelName = modelName
        self.providerName = providerName
        self.checkpointPolicy = checkpointPolicy
        self.images = images
        if let events {
            self.events = events
        } else {
            let own = LoopEvents()
            SpinDetection(own)
            CallRule(own)
            self.events = own
        }
    }

    /// 系统提示词只有一整段的写法
    public init(
        model: any LanguageModel, tools: any ToolExecuting, sensors: (any Sensing)?, system: String,
        maxSteps: Int? = nil, inbox: SessionCore.AgentInbox? = nil, compactor: any Compacting = NoCompaction(),
        modelName: String? = nil, providerName: String = "vela", checkpointPolicy: SessionCheckpointPolicy? = nil,
        images: any SessionImageStoring = NoSessionImages(), events: LoopEvents? = nil,
        persistedText: @escaping @Sendable (String) -> String = { $0 }
    ) {
        self.init(model: model, tools: tools, sensors: sensors,
                  systemParts: [SystemPromptPart(name: Self.systemPromptPartName, text: system)], maxSteps: maxSteps, inbox: inbox,
                  compactor: compactor, modelName: modelName, providerName: providerName, checkpointPolicy: checkpointPolicy,
                  images: images, events: events, persistedText: persistedText)
    }

    /// 切换期间保留(ADR-0033 第 11.8 节):还没改写的调用方按旧签名建循环,带旧的两格收件口与「运行在账上的第一条序号」。
    /// 新循环不读旧收件口(运行中的插话要等运行器改接新收件口),也不认识账的序号。
    public init(
        model: any LanguageModel, tools: any ToolExecuting, sensors: (any Sensing)?, system: String,
        maxSteps: Int? = nil, inbox: AgentInbox?, compactor: any Compacting = NoCompaction(),
        modelName: String? = nil, runFirstSeq: Int? = nil, events: LoopEvents? = nil
    ) {
        self.init(model: model, tools: tools, sensors: sensors, system: system, maxSteps: maxSteps, inbox: nil as SessionCore.AgentInbox?,
                  compactor: compactor, modelName: modelName, events: events)
    }

    /// 一步里用的内部信号:「请求出错后」的挂钩说重试(ADR-0026 4.1),从压缩检查起重来
    private struct RetryStep: Error {
        let delay: Duration
    }

    /// 挂钩改回复改出了边(只能减不能加),按挂钩出错算(ADR-0028 第 4 节)
    private struct ReplyEditRejected: Error {
        let detail: String
    }

    /// 检查点排不出去:按出错收尾。
    private struct CheckpointFailed: Error {
        let underlying: any Error
    }

    /// 一次成功的流:回复、结束原因、接口回报的用量(没回报的为 nil)、逐字流的记录。
    private struct Replied {
        var message = AssistantMessage(text: "")
        var finish: ModelFinishReason?
        var usage: TokenUsage?
        var stream: [AssistantStreamRecord] = []
    }

    private enum StepEnd {
        /// 这一步做完了,接着走下一步
        case next
        /// 这一轮到此为止
        case turn(LoopOutcome)
    }

    /// 下一轮的轮号:日志里最后一条 `turn/start` 的轮号加一(与轮界投影的 `lastTurn + 1` 是同一个数)。
    public static func nextTurn(in session: SessionLog) -> Int {
        for event in session.snapshotEvents().reversed() {
            if case .turnStart(let data) = event.data { return data.turn + 1 }
        }
        return 1
    }

    /// 一轮:步边界(收插队格 → 挂钩 → 压缩检查 → 发请求)→ 执行 → 下一个步边界……
    /// 模型这一步没有再调工具、插队格里又是空的,这一轮结束(ADR-0024 4.4 第 3 条);排队格由运行器处理。
    /// 连着 `stuckStepLimit` 步调用都被拦下(或空转识别的另两路信号到了数),空转识别在步边界上提前收口(读进插话后重数),收件口不动。
    /// 一步可以执行多个调用(ADR-0026 第 7 节):按模型给的顺序,遇到第一个要看最新屏幕的调用为止,后面的不执行;
    /// 声明了能同时跑的只读调用与同组的一起跑,一个失败不拦其余的,结果按模型给的顺序入账。
    /// 步数按这一轮计,插队接着当前这件事数。`maxSteps` 为 nil 时不设上限;给了值时到上限以 `hitStepLimit` 收口,收件口不动,
    /// 最后一步模型已收口、只是插队格里还有话时不算到上限(那批话由运行器另开一轮)。
    /// - Parameters:
    ///   - session: 这一轮写进的那场会话;轮号接着日志里最后的轮。
    ///   - opening: 这一轮开头的输入,由循环入账(ADR-0028):运行器不自己入账,「用户的话进来时」只有一条路
    /// - Throws: 一律是 `LoopAborted`(日志已配对、`turn/end` 已落):打断(`CancellationError`)、
    ///   放行被拒(`GateDenied`)、出错(模型请求出错 reason `modelErrorReason`;执行器抛的其他错误 reason `toolErrorReason`;
    ///   挂钩抛错 reason「挂钩出错:〈挂钩名〉」)
    public func run(_ session: SessionLog, opening: [OpeningInput] = []) async throws -> LoopOutcome {
        let events = self.events
        let turn = Self.nextTurn(in: session)
        let runFirstSeq = session.seq.value
        var lastToolOK = true
        var lastText = ""
        /// 这次运行里各条回复的用量合计
        var usage: TokenUsage?
        /// 上一个步边界之后入账的调用与结果:下一个步边界交给挂钩(这一轮的第一步为 nil)
        var lastOutcomes: [CallOutcome]?
        /// 这一步步内的调用与入账的结果,收齐就是 `lastOutcomes`
        var stepOutcomes: [CallOutcome] = []
        /// 这一步回复里的调用(中止时给还没有结果的补配对)
        var stepCalls: [ToolCall] = []
        // 这里只用已用过的调用 id,不取图的字节
        let start = try SessionRequestAssembly.history(of: session, images: NoSessionImages())
        /// 日志里已用过的调用 id:模型(或客户端的兜底)给了重复的就改写,任务卡、步骤全文都按调用 id 对步
        var usedCallIDs = start.usedCallIDs
        let modelLabel = modelName ?? Self.unspecifiedModel

        /// 这一步的请求尾部,分两种记法(ADR-0028 第 4 节):每步都会变的与不常变的都记进 `vela/request-tail`
        struct StepTail {
            var perStep: [String] = []
            var steady: [String] = []

            init(_ addition: TailAddition) {
                perStep = addition.perStep.filter { !$0.isEmpty }
                steady = addition.steady.filter { !$0.isEmpty }
            }

            /// 每步都会变的那一段
            var stamped: String? { perStep.isEmpty ? nil : perStep.joined(separator: "\n") }
            /// 不常变的那一段里的记忆目录(原有的字段),与排在它后面的
            var catalog: String? { steady.first }
            var steadyTail: String? { steady.count > 1 ? steady.dropFirst().joined(separator: "\n") : nil }
            /// 发出去的整条尾部:每步都会变的在前、不常变的在后,中间换行。
            var text: String? {
                let parts = [stamped, steady.isEmpty ? nil : steady.joined(separator: "\n")].compactMap { $0 }
                return parts.isEmpty ? nil : parts.joined(separator: "\n")
            }
        }

        @discardableResult
        func put(_ data: SessionEventData, surfaceOp: SurfaceOp? = nil, sourceEventSeqs: [SessionSeq]? = nil) throws -> SessionEvent {
            try session.append(data, surfaceOp: surfaceOp, sourceEventSeqs: sourceEventSeqs)
        }

        /// 用户的话入账:开场输入、插队、挂钩追加的都是 `user/message`。挂钩追加的带是哪个挂钩加的(在消息来源里)。
        func recordUser(_ content: [ContentBlock], id: String, hook: String? = nil) throws {
            try put(.userMessage(UserMessage(id: id, content: content,
                                             source: SessionRequestAssembly.userSource(hook: hook))),
                    surfaceOp: .append)
        }

        /// 挂钩追加的条目(只许是用户角色的话,带是哪个挂钩加的)
        func recordAdded(_ added: AddedEntries) async throws {
            for entry in added.entries {
                try recordUser([.text(TextBlock(text: entry.text))], id: UUID().uuidString, hook: entry.hook)
            }
        }

        /// 回复入账:`assistant/message`,带逐字流与用量。被打断的半句带 `interrupted`。
        func recordReply(_ message: AssistantMessage, step number: Int, usage: TokenUsage?, stream: [AssistantStreamRecord],
                         interrupted: Bool = false) throws {
            try put(.assistantMessage(AssistantMessageData(
                turn: turn, step: number,
                message: SessionCore.AssistantMessage(id: UUID().uuidString, content: SessionRequestAssembly.content(of: message),
                                                      source: ModelMessageSource(provider: providerName, model: modelLabel)),
                stream: stream, usage: usage.map(SessionRequestAssembly.usage), interrupted: interrupted ? true : nil)),
            surfaceOp: .append)
        }

        /// 没产出消息的一次尝试入账(`assistant/attempt`):被打断且没说出字、或请求出错。
        func recordAttempt(step number: Int, stream: [AssistantStreamRecord]) throws {
            try put(.assistantAttempt(AssistantAttemptData(turn: turn, step: number, stream: stream)))
        }

        /// 工具结果入账:成败在消息上,效果分档、耗时、外存的图、给用户看的卡在 `meta` 上。
        func recordResult(_ call: ToolCall, _ result: ToolResult, step number: Int, milliseconds: Int64? = nil) throws {
            var meta: [String: JSONValue] = [:]
            if let effect = result.effect { meta["effect"] = .string(SessionRequestAssembly.effectName(effect)) }
            if let milliseconds { meta["ms"] = .number(Double(milliseconds)) }
            if result.ok, let card = result.card?.json { meta["card"] = card }
            if let jpeg = result.image, !jpeg.isEmpty {
                meta["image"] = .string(try images.put(jpeg, session: session.id, seq: session.seq.value))
            }
            try put(.toolResult(ToolResultData(
                turn: turn, step: number,
                message: ToolResultMessage(id: UUID().uuidString, content: [.text(TextBlock(text: result.detail))],
                                           source: ToolMessageSource(callId: call.id), toolCallId: call.id,
                                           isError: result.ok ? nil : true),
                meta: meta.isEmpty ? nil : .object(meta))),
            surfaceOp: .append)
        }

        /// 中止时补配对:日志照记。
        func pair(_ result: ToolResult, for call: ToolCall) async throws {
            try recordResult(call, result, step: currentStep)
        }

        /// 这些调用里日志上还没有结果的
        func open(_ calls: [ToolCall]) -> [ToolCall] {
            var answered = Set<String>()
            for event in session.snapshotEvents() {
                if case .toolResult(let data) = event.data { answered.insert(data.message.toolCallId) }
            }
            return calls.filter { !answered.contains($0.id) }
        }

        /// 出错收尾时补配对(工单 13):日志上还没有结果的调用各补一条。已经有的不补——结果入了账、
        /// 只是接播报的人出的错,再补就一个调用两条结果
        func pairOpen(_ calls: [ToolCall], detail: (ToolCall) -> String) async throws {
            for call in open(calls) {
                try recordResult(call, .failure(detail(call)), step: currentStep)
            }
        }

        /// 整场会话里还没有结果的调用(这一轮回复入了账、还没逐个执行就出了错)
        func openCalls() -> [ToolCall] {
            var every: [ToolCall] = []
            for event in session.snapshotEvents() {
                guard case .assistantMessage(let data) = event.data else { continue }
                every += SessionRequestAssembly.reply(from: data.message.content).calls
            }
            return open(every)
        }

        /// 一个调用的结果入账,记进这一步的下场
        func take(_ call: ToolCall, result: ToolResult, delivered: Bool, step number: Int, milliseconds: Int64? = nil) async throws {
            try recordResult(call, result, step: number, milliseconds: delivered ? milliseconds : nil)
            stepOutcomes.append(CallOutcome(call: call, result: result, delivered: delivered))
        }

        /// 可打断的工具被取消时以失败结果返回(不抛):真实结果已入账,这里只认取消收尾
        func stopIfCancelled() async throws {
            guard Task.isCancelled else { return }
            try await pairOpen(stepCalls) { _ in "已取消:会话被打断" }
            throw LoopAborted(reason: LoopAborted.interruptedReason, underlying: CancellationError())
        }

        /// 一批同时跑的调用(ADR-0026 第 7 节):最多 `concurrentCallLimit` 个一起,超出排队;全部回来(或出了要中止的错)之后
        /// 按模型给的顺序入账。一个失败不拦其余的;要中止整个任务的错以先观察到的为准,其余在跑的取消、等它们收手,
        /// 已经回来的真实结果照样入账
        func together(_ batch: [(call: ToolCall, index: Int)], step number: Int) async throws {
            struct Returned: Sendable {
                let slot: Int
                /// nil = 还没排到
                let result: Result<(result: ToolResult, milliseconds: Int64?), any Error>?
                let executed: Bool
            }
            func schedule(_ group: inout TaskGroup<Returned>, slot: Int) {
                let item = batch[slot]
                group.addTask {
                    var executed = false
                    var milliseconds: Int64?
                    do {
                        let result = try await perform(item.call, step: number, at: item.index, executed: &executed,
                                                       session: session, turn: turn, milliseconds: &milliseconds)
                        return Returned(slot: slot, result: .success((result, milliseconds)), executed: executed)
                    } catch {
                        return Returned(slot: slot, result: .failure(error), executed: executed)
                    }
                }
            }

            var returned = batch.indices.map { Returned(slot: $0, result: nil, executed: false) }
            var first: (slot: Int, error: any Error, executed: Bool)?
            await withTaskGroup(of: Returned.self) { group in
                var next = 0
                while next < min(Self.concurrentCallLimit, batch.count) {
                    schedule(&group, slot: next)
                    next += 1
                }
                for await came in group {
                    returned[came.slot] = came
                    if case .failure(let error)? = came.result, first == nil {
                        first = (came.slot, error, came.executed)
                        group.cancelAll() // 在跑的取消;取消后自己收手,结果照常回来
                    }
                    // 出了要中止的错就不再排后面的:它们还没开始,收场时补配对
                    if first == nil, next < batch.count {
                        schedule(&group, slot: next)
                        next += 1
                    }
                }
            }
            if let first {
                // 按模型给的顺序收这一批的场:回来的真结果入账,没回来的(出错的、被取消的、没排到的)各补一条;
                // 这一批之后还没走到的调用也补上。日志上仍是模型给的顺序
                let classed = classifying(first.error, executed: first.executed, beside: true)
                for (slot, item) in batch.enumerated() {
                    if case .success(let came)? = returned[slot].result {
                        try await take(item.call, result: came.result, delivered: returned[slot].executed, step: number,
                                       milliseconds: came.milliseconds)
                    } else {
                        try await pair(.failure(slot == first.slot ? classed.failedDetail : classed.otherDetail), for: item.call)
                    }
                }
                try await pairOpen(stepCalls) { _ in classed.otherDetail }
                // 循环自己抛的中止带着原来的原因照旧往上抛(也先收场:已经回来的真结果不丢);其余的按归类包一层
                if let aborted = first.error as? LoopAborted { throw aborted }
                throw LoopAborted(reason: classed.reason, underlying: classed.underlying)
            }
            for (slot, item) in batch.enumerated() {
                guard case .success(let came)? = returned[slot].result else { continue }
                try await take(item.call, result: came.result, delivered: returned[slot].executed, step: number,
                               milliseconds: came.milliseconds)
                if returned[slot].executed { lastToolOK = came.result.ok }
            }
            try await stopIfCancelled()
        }

        /// 一个调用出了要中止整个任务的错,整理成收场的几样:交付形态的原因与原来的错,出错的那一个与其余调用补配对的话。
        /// `beside`:它是和别的调用同时跑的(ADR-0026 第 7 节)——其余的不是「前一个动作」连累的,是同一步的调用
        func classifying(_ error: any Error, executed: Bool, beside: Bool)
            -> (reason: String, underlying: any Error, failedDetail: String, otherDetail: String) {
            let reason: String, failedDetail: String, otherDetail: String
            let underlying: any Error
            switch error {
            case let denied as GateDenied:
                reason = LoopAborted.deniedReason
                failedDetail = "已取消:放行被拒——\(denied.reason)"
                otherDetail = "已取消:会话被打断"
                underlying = denied
            case is CancellationError:
                reason = LoopAborted.interruptedReason
                failedDetail = executed ? "已执行,结果没记进会话日志:会话被打断" : "已取消:会话被打断"
                otherDetail = "已取消:会话被打断"
                underlying = CancellationError()
            case let failure as LoopHookFailure:
                // 挂钩出错(ADR-0028):这一轮照出错收尾,日志照样配齐,原因里写明是哪个挂钩
                reason = "\(LoopAborted.hookErrorReason):\(failure.hook)"
                failedDetail = executed ? "已执行,结果没记进会话日志:挂钩出错:\(failure.hook)" : "未执行:挂钩出错:\(failure.hook)"
                otherDetail = beside ? "未执行:同一步的调用出错" : "未执行:前一个动作出错"
                underlying = failure.underlying
            default:
                reason = LoopAborted.toolErrorReason
                failedDetail = "出错:\(error.localizedDescription)"
                otherDetail = beside ? "未执行:同一步的调用出错" : "未执行:前一个动作出错"
                underlying = error
            }
            return (reason, underlying, failedDetail, otherDetail)
        }

        /// 单独执行的一个调用出了要中止整个任务的错:日志上还没有结果的调用各补一条(已经入账的真结果不动),整理成交付形态
        func aborting(_ error: any Error, failed call: ToolCall, executed: Bool, beside: Bool) async -> LoopAborted {
            if let aborted = error as? LoopAborted { return aborted }
            let classed = classifying(error, executed: executed, beside: beside)
            try? await pairOpen(stepCalls) { $0.id == call.id ? classed.failedDetail : classed.otherDetail }
            return LoopAborted(reason: classed.reason, underlying: classed.underlying)
        }

        /// 系统提示词对齐到各段(ADR-0026 第 22 节):开头能不动就不动,变了的段追加在末尾,前缀断了才并回开头。
        /// 一轮开头与每次拼请求时各对一次:一轮中途压缩过或工具清单变了也会并回。
        /// 工具清单按平时那份看,收尾一问不带工具不算变了。
        func ensureSystemPrompt() throws {
            try SystemPromptAdmission.admit(systemParts, into: session, turn: turn, provider: providerName, model: modelLabel,
                                            tools: tools.specs, persisted: persistedText)
        }

        /// 发出去的系统提示词:面上开头那条的正文。
        func systemHead() -> String {
            guard let node = try? session.surface().systemNodes.first,
                  case .systemMessage(let data)? = session.eventAt(seq: node.seq)?.data else { return "" }
            return SessionRequestAssembly.text(of: data.message.content)
        }

        /// 请求头(ADR-0024 4.8 第 9 条):每个会话的第一条请求、配置或工具清单变了、最近一次压缩成功之后的第一次请求,各记一条。
        /// 控制项是配置的一部分,变了也算配置变了。压缩之后那一条标 `series`:它开启一条新的模型消息序列。
        func ensureRequestHeader(specs: [ToolSpec], controls: RequestControls) throws {
            let hasEffort = controls.thinkingEffort != nil, hasMax = controls.maxOutputTokens != nil
            let header = EpochHeader(
                config: LlmCallConfig(provider: providerName, model: modelLabel, reasoningEffort: controls.thinkingEffort,
                                      maxTokens: controls.maxOutputTokens),
                adapterDefaults: (hasEffort || hasMax)
                    ? LlmCallConfigAdapterDefaults(reasoningEffort: hasEffort ? true : nil, maxTokens: hasMax ? true : nil) : nil,
                tools: specs.isEmpty ? nil : specs.map(SessionRequestAssembly.schema(of:)))
            let log = session.snapshotEvents()
            guard let last = SystemPromptAdmission.latestRequestHeader(in: log) else {
                try put(.requestHeader(RequestHeaderData(header: header, reason: .initial)))
                try put(.requestContext(RequestContext(provider: providerName, model: modelLabel)))
                return
            }
            let summarized = log[log.index(after: last.index)...].contains { if case .compactionSummary = $0.data { return true }; return false }
            if last.header == header, !summarized { return }
            try put(.requestHeader(RequestHeaderData(header: header, reason: summarized ? .series : .change,
                                                     startsSeries: summarized ? true : nil)))
        }

        /// 请求尾部原文(每条请求一条):每步都会变的那一段、记忆目录、不常变的话、思考开关。
        func recordRequestTail(_ tail: StepTail, controls: RequestControls) throws {
            var payload: [String: JSONValue] = [:]
            if let stamped = tail.stamped { payload["runtimeContext"] = .string(stamped) }
            if let catalog = tail.catalog { payload["memoryCatalog"] = .string(catalog) }
            if let steady = tail.steadyTail { payload["steadyTail"] = .string(steady) }
            if let thinking = controls.thinking { payload["thinking"] = .bool(thinking) }
            if !payload.isEmpty {
                try put(.plugin(PluginRecord(type: VelaRecordType.requestTail.rawValue, data: .object(payload))))
            }
        }

        /// 收插队格:攒下的几句一次全收,各入账一条 `user/message`,每条先问「用户的话进来时」。
        /// 只在步边界调用——上一步的工具结果都已入账,插话不会隔开调用与它的结果。
        func readSteer() async throws {
            guard let inbox else { return }
            for message in try inbox.claim(.nextStep, turn: turn) {
                let seq = session.seq.value
                let added = try await events.emit(InputDidArrive(text: SessionRequestAssembly.text(of: message.content), id: message.id,
                                                                 seq: seq, opening: false))
                try put(.userMessage(message), surfaceOp: .append)
                try await recordAdded(added)
            }
        }

        var hasSteer: Bool { (try? inbox?.nextStep.isEmpty) == false }

        /// 一轮开头的输入入账。不播报「读进输入」:它不是从插队格读走的
        func admit(_ input: OpeningInput) async throws {
            let added = try await events.emit(InputDidArrive(text: input.text, id: input.id, seq: session.seq.value, opening: true))
            try recordUser(input.content, id: input.id ?? UUID().uuidString)
            try await recordAdded(added)
        }

        /// 观察入账:每一步都记一条 `vela/observation`(文本、采集时刻、取观察花的毫秒数、外存的图);给模型看的那份是一条
        /// 来源 `runtime-context` 的 `user/message`,每份都追加(照 DSH 的 `RuntimeContextProjection` 记运行时上下文的做法)。
        /// 「只带最新一份」(ADR-0033 第 1 节第 9 条)在拼请求时做(`SessionRequestAssembly.history`),不在日志里盖:
        /// surface 替换是把新节点放在被盖节点的原位,拿它盖前一条观察,最新的一份会一直停在第一份观察的位置(开场输入之后),
        /// 不再像旧账那样排在历史末尾,后面整段历史也每步都失去缓存前缀。
        func recordObservation(_ observation: Observation, milliseconds: Int64) throws {
            var payload: [String: JSONValue] = [
                "text": .string(observation.text),
                "capturedAt": .number(observation.capturedAt),
                "ms": .number(Double(milliseconds)),
            ]
            var image: String?
            if let jpeg = observation.imageJPEG, !jpeg.isEmpty {
                let name = try images.put(jpeg, session: session.id, seq: session.seq.value)
                image = name
                payload["image"] = .string(name)
            }
            try put(.plugin(PluginRecord(type: VelaRecordType.observation.rawValue, data: .object(payload))))
            try put(.userMessage(UserMessage(id: UUID().uuidString,
                                             content: SessionRequestAssembly.observationContent(text: observation.text, image: image),
                                             source: .runtimeContext(RuntimeContextMessageSource()))),
                    surfaceOp: .append)
        }

        /// 压缩检查口:压缩只在会话日志上追加。交回给模型的历史有没有变——只记了失败警告(开始 + 带原因的结束)不算,
        /// 超长重发时历史没变就不白发。
        func compact(_ reason: CompactionReason, _ envelope: RequestEnvelope) async -> Bool {
            await compactor.compact(session, turn: turn, envelope: envelope, reason: reason)
        }

        /// 拼一次请求:问「请求发出前」拿控制项,记下请求头与请求尾部。条目取自给模型的历史,尾部按请求尾部记录的拼法。
        func request(step number: Int, tail: StepTail, wrapping: Bool) async throws -> ModelRequest {
            try ensureSystemPrompt()
            let history = try SessionRequestAssembly.history(of: session, images: images)
            let items = history.items
            let specs = wrapping ? [] : ToolLoading.sent(tools.specs, in: items)
            let system = history.system ?? ""
            let asked = RequestWillSend(step: number, request: ModelRequest(system: system, items: items, tools: specs, runtimeContext: tail.text),
                                        controls: RequestControls())
            let controls = try await events.emit(asked)
            try ensureRequestHeader(specs: specs, controls: controls)
            try recordRequestTail(tail, controls: controls)
            return ModelRequest(system: system, items: items, tools: specs, runtimeContext: tail.text, controls: controls, sessionID: session.id)
        }

        /// 发一次请求,收完这条流:文字增量边收边攒(`spoken`,被打断时入账)、边播报;结束原因与用量在 `done` 之前到。
        /// 出错的流没有 `done`,以抛错结束;流没给 `done` 就断了,是取消就报取消,否则算断流。
        /// 逐字流记进 `stream`:文字增量按到达间隔打包成一段,结束原因与用量各一条原始块——照 DSH 的写法
        /// (`StreamChunk`:结束块 `{type: finish, reason}`、用量块 `{type: usage, usage}`,ADR-0033 第 13 节)。
        /// 发完为止的记录随回复入账;中途断掉的留在 `stream` 里,随被打断的半句或没产出消息的尝试入账。
        /// 发给模型之前过一个检查点:排不出去就不发(fail-closed)。
        func ask(_ request: ModelRequest, spoken: inout String, stream: inout [AssistantStreamRecord]) async throws -> Replied {
            var reply = Replied()
            var deltas: [String] = []
            var intervals: [Int] = []
            var firstAt: Int64?
            var previousAt: Int64?
            func textRecords() -> [AssistantStreamRecord] {
                guard let firstAt else { return [] }
                return [.textChunks(AssistantTextChunkRun(time0: firstAt, index: reasoningFirst ? 1 : 0, dt: intervals, texts: deltas))]
            }
            var reasoningFirst = false
            do {
                try await checkpointPolicy?.beforeModelRequest(session)
                for try await event in model.stream(request) {
                    let now = currentEpochMilliseconds()
                    switch event {
                    case .textDelta(let text):
                        spoken += text
                        deltas.append(text)
                        intervals.append(previousAt.map { Int(now - $0) } ?? 0)
                        if firstAt == nil { firstAt = now }
                        previousAt = now
                        try await events.emit(TextDelta(text))
                    case .finished(let reason):
                        reply.finish = reason
                        reply.stream.append(.chunk(time: now, chunk: .object([
                            "type": .string("finish"), "reason": SessionRequestAssembly.finishReason(reason),
                        ])))
                    case .usage(let usage):
                        reply.usage = usage
                        reply.stream.append(.chunk(time: now, chunk: .object([
                            "type": .string("usage"), "usage": HookWire.json(SessionRequestAssembly.usage(usage)),
                        ])))
                    case .done(let message):
                        reply.message = message
                        reasoningFirst = !(message.reasoning ?? "").isEmpty
                        if reasoningFirst {
                            reply.stream.append(.reasoningChunks(AssistantTextChunkRun(time0: now, index: 0, dt: [],
                                                                                       texts: [message.reasoning ?? ""])))
                        }
                        reply.stream = textRecords() + reply.stream
                        return reply
                    }
                }
                // 消费方任务被取消时流会静默结束(next() 返回 nil)——那是取消,不是模型的错
                try Task.checkCancellation()
                throw ModelStreamIncomplete()
            } catch {
                stream += textRecords() + reply.stream
                if error is CancellationError == false, Task.isCancelled { throw CancellationError() }
                throw error
            }
        }

        var currentStep = 0

        /// 一步:步边界只过一次(挂钩 → 收插队格 → 追加条目 → 拼请求尾部),然后一次或多次尝试:
        /// 压缩检查 → 再收一次插队 → 取观察 → 发请求 → 入账 → 执行调用。
        /// 步的开始与结束各记一条事件;这一步出了错,先给它还没有结果的调用补上结果,再记步的结束。
        /// - Parameter wrapUp: 收尾那一问(ADR-0026 第 6 节)要往请求尾部加的话;nil = 寻常的一步。
        ///   收尾那一步不读插队格、不带工具;步边界照常问(要尾部的话),但不认收口。
        func step(_ number: Int, wrapUp: TailAddition?) async throws -> StepEnd {
            currentStep = number
            try put(.stepStart(StepStartData(turn: turn, step: number)))
            do {
                // 下一次请求边界:把上一步提交的那批先落盘(第一步那一次是故意的空操作)。
                try await checkpointPolicy?.atNextRequestBoundary(session)
                let end = try await stepBody(number, wrapUp: wrapUp)
                try put(.stepEnd(StepEndData(turn: turn, step: number)))
                return end
            } catch {
                // 兜底配对:出错的地方在逐个执行之前(调用编排的挂钩出错、接回复入账播报的人出错)时,
                // 回复里的调用还没有结果——各补一条,交出去的日志不留「有调用、没结果」
                let reason = Self.aborted(error).reason
                try? await pairOpen(openCalls()) { _ in reason == LoopAborted.interruptedReason ? "已取消:会话被打断" : "未执行:\(reason)" }
                _ = try? put(.stepEnd(StepEndData(turn: turn, step: number)))
                throw error
            }
        }

        func stepBody(_ number: Int, wrapUp: TailAddition?) async throws -> StepEnd {
            // 步边界(ADR-0024 4.4 第 2 条):挂钩 → 收插队格 → 压缩检查 → 发请求。
            // 先问挂钩再收插队格:收了口就不收了,格子里的留给运行器挪去排队;没收口,读进的插话排在挂钩追加的条目前面。
            // 压缩可能不快,压缩期间到的插话在发请求前再收一次(压缩期间被停止就不再收)
            let wrapping = wrapUp != nil
            let boundary = try await events.emit(StepBoundary(step: number, stepLimit: maxSteps, previous: lastOutcomes,
                                                              hasSteer: !wrapping && hasSteer))
            if !wrapping, let ending = boundary.ending {
                return .turn(LoopOutcome(finalText: lastText, lastToolOK: lastToolOK, hitStepLimit: false,
                                         stuck: ending.stuck, boundaryEnding: ending, usage: usage, turn: turn, lastStep: number))
            }
            if !wrapping { try await readSteer() }
            try await recordAdded(boundary.added)
            let tail = StepTail(boundary.tail.merging(wrapUp ?? .noOpinion))
            /// 请求里带的工具:收尾一问不带;用到才加载的只带历史里加载过的(压缩可能盖掉,每次现算)
            func sentSpecs() -> [ToolSpec] {
                guard !wrapping else { return [] }
                let items = (try? SessionRequestAssembly.history(of: session, images: NoSessionImages()))?.items ?? []
                return ToolLoading.sent(tools.specs, in: items)
            }
            // 这一步看不看屏幕,一步只问一次
            let due: (any Sensing)? = if let sensors, await sensors.isDue() { sensors } else { nil }
            // 每次用时现算:压缩之后开头可能被并过,不能留旧值
            func envelope() -> RequestEnvelope {
                RequestEnvelope(system: systemHead(), tools: sentSpecs(), runtimeContext: tail.text,
                                runFirstSeq: runFirstSeq, observes: due != nil)
            }

            /// 一次尝试。重试不再问步边界:收口、追加条目、尾部加话一步只算一次,空转识别也不会把上一步重数一遍
            func attempt(_ tryNumber: Int) async throws -> StepEnd {
                if try await events.emit(CompactionWillRun(step: number, envelope: envelope())) != .skipCompaction {
                    _ = await compact(.stepBoundary, envelope())
                }
                try checkCancellation()
                if !wrapping { try await readSteer() }
                // 「思考中」照旧在取观察之前发:界面一进这一步就知道在想了。ADR 第 3 节的示意把它画在取观察之后,
                // 那会让界面晚一拍(等截完屏);这里不改顺序
                try await events.emit(Thinking(step: number))
                if let due {
                    // 传感器负责取,「取观察之后」的挂钩负责改
                    let startedAt = Date()
                    let taken = ObservationWillRecord(step: number, observation: await due.observe())
                    let observation = taken.amended(by: try await events.emit(taken)).observation
                    try recordObservation(observation, milliseconds: Int64(Date().timeIntervalSince(startedAt) * 1000))
                }

                var reply = Replied()
                /// 这一问已经吐出来的字:被打断时作为一条带「被打断」标记的回复入账(ADR-0026 4.3)
                var spoken = ""
                var stream: [AssistantStreamRecord] = []
                /// 强制压缩后重发过了:再超长就不重发了
                var resent = false
                do {
                    do {
                        let sent = try await request(step: number, tail: tail, wrapping: wrapping)
                        reply = try await ask(sent, spoken: &spoken, stream: &stream)
                    } catch let overflow as ContextWindowExceeded {
                        // 接口报上下文超长(ADR-0024 4.8 第 3 条):强制压缩一次再重发一次(强制压缩不问「压缩之前」);
                        // 给模型的历史没变(压不出东西、或摘要在退避中)就不白发,重发仍超长也不再来——都按模型出错收尾。
                        // 上下文超长不算「请求出错后」,不问重试(ADR-0026 4.1)
                        guard !resent, await compact(.contextOverflow, envelope()) else {
                            throw LoopAborted(reason: LoopAborted.modelErrorReason, underlying: overflow)
                        }
                        try Task.checkCancellation()
                        resent = true
                        let sent = try await request(step: number, tail: tail, wrapping: wrapping)
                        reply = try await ask(sent, spoken: &spoken, stream: &stream)
                    }
                } catch let aborted as LoopAborted {
                    throw aborted
                } catch let failure as LoopHookFailure {
                    // 挂钩出错就是挂钩出错(ADR-0028 第 4 节):请求这条路上「请求发出前」的挂钩、「文字增量」
                    // 「压缩之前」的接的人抛的错,不算请求出错,不问重试;交给外层按挂钩出错收尾
                    throw failure
                } catch is CancellationError {
                    // 被打断:已经说出的文字先入账,再中止(ADR-0026 4.3)
                    try await settleInterrupted(spoken, reply: reply, stream: stream, step: number)
                    throw LoopAborted(reason: LoopAborted.interruptedReason, underlying: CancellationError())
                } catch let failed as CheckpointFailed {
                    if Task.isCancelled {
                        try await settleInterrupted(spoken, reply: reply, stream: stream, step: number)
                        throw LoopAborted(reason: LoopAborted.interruptedReason, underlying: CancellationError())
                    }
                    throw LoopAborted(reason: LoopAborted.modelErrorReason, underlying: failed.underlying)
                } catch {
                    // 运行被停止、错是取消带出来的(URLSession 取消那一类):同上——不算请求出错,不问重试
                    if Task.isCancelled {
                        try await settleInterrupted(spoken, reply: reply, stream: stream, step: number)
                        throw LoopAborted(reason: LoopAborted.interruptedReason, underlying: CancellationError())
                    }
                    // 请求出错后(ADR-0026 4.1;强制压缩后重发的那次出错也走这里):这次没产出消息的尝试入账;
                    // 挂钩说重试就重来(从压缩检查起,照常重取观察),并记一条重试;都没意见、或明确放弃,按模型出错收尾。
                    // 重发的只记完整的回复:这一问吐了一半的字不入账,下一条「思考中」让界面清掉草稿。
                    // 试到保险上限就不问了:防「永远说重试」的挂钩把循环卡死
                    try recordAttempt(step: number, stream: stream)
                    guard tryNumber < Self.attemptCeiling else {
                        throw LoopAborted(reason: LoopAborted.modelErrorReason, underlying: error)
                    }
                    let decision = try await events.emit(RequestDidFail(step: number, attempt: tryNumber, error: error))
                    if decision.decided, let delay = decision.delay {
                        try put(.plugin(PluginRecord(type: VelaRecordType.retry.rawValue, data: .object([
                            "attempt": .number(Double(tryNumber)),
                            "delayMs": .number(Double(delay.components.attoseconds / 1_000_000_000_000_000)),
                            "error": .string(error.localizedDescription),
                        ]))))
                        throw RetryStep(delay: delay)
                    }
                    throw LoopAborted(reason: LoopAborted.modelErrorReason, underlying: error)
                }
                // 收尾那一问不带工具:模型回了调用也不留。
                // 输出被截断(ADR-0026 4.2)也一样:回复里的调用全部不留,写完的也不留——留着而没有结果,下一轮请求就带着
                // 「有调用、没结果」的历史,OpenAI 兼容接口按惯例会拒;主 Agent 是一本长期账,一次中招就轮轮出错
                let truncated = reply.finish == .length
                let dropped = wrapping || truncated ? reply.message.calls.count : 0
                // 丢的只是调用:思考照旧留着——回传时下次请求还带着它(ADR-0026 第 5 节)
                var message = dropped > 0 ? AssistantMessage(text: reply.message.text, reasoning: reply.message.reasoning)
                    : Self.uniquingCallIDs(reply.message, used: &usedCallIDs)
                let willRecord = ReplyWillRecord(step: number, reply: message, wrapUp: wrapping)
                let edit = try await events.emit(willRecord)
                // 只能减不能加:改完循环校验,不过按挂钩出错算
                guard edit.validates(against: message) else {
                    throw LoopHookFailure(hook: edit.hook ?? ReplyWillRecord.name, event: ReplyWillRecord.name,
                                          underlying: ReplyEditRejected(detail: "回复只能减不能加:留下的调用得是原回复里的一段,文字得是原文删出来的"))
                }
                message = willRecord.amended(by: edit).reply
                // 用量随回复入账(ADR-0026 第 3 节)
                try recordReply(message, step: number, usage: reply.usage, stream: reply.stream)
                if let replyUsage = reply.usage { usage = usage?.adding(replyUsage) ?? replyUsage }
                lastText = message.text
                lastOutcomes = []
                stepOutcomes = []
                stepCalls = message.calls
                if truncated, !wrapping {
                    // 输出被截断:这一轮按「输出被截断」收尾,已写的内容照常入账、上屏(提示由运行器出)。
                    // 收尾那一问自己被截断不算:结局仍是到墙或原地打转
                    return .turn(LoopOutcome(finalText: message.text, lastToolOK: lastToolOK, hitStepLimit: false,
                                             stuck: false, truncated: true, droppedCalls: dropped, usage: usage, turn: turn,
                                             lastStep: number))
                }
                if message.calls.isEmpty {
                    // 不再调工具,但插队格里还有话:这一轮没完,下一个步边界读它(步数接着数);
                    // 已是最后一步就照常收口,那批话由运行器另开一轮
                    if !wrapping, allowsStep(after: number), hasSteer { return .next }
                    return .turn(LoopOutcome(finalText: message.text, lastToolOK: lastToolOK, hitStepLimit: false, stuck: false,
                                             usage: usage, turn: turn, lastStep: number))
                }

                // 调用编排(ADR-0026 第 7 节;ADR-0028):前面挂钩定下的后面不再改,都没说的按「执行(单独)」。
                // 按模型给的顺序走:不执行的各回一条结果(协议要求每个调用都有结果);单独执行的回来就入账;
                // 连着的「可与同组的同时」凑成一批同时跑,整批回来后按模型给的顺序入账。一个失败不拦其余的
                let plan = try await events.emit(PlanCalls(step: number, calls: stepCalls,
                                                           declarations: Self.declarations(for: stepCalls, in: tools.specs)))
                let verdicts = stepCalls.indices.map { plan.verdicts[$0] ?? .run }
                var index = 0
                while index < stepCalls.count {
                    let call = stepCalls[index]
                    switch verdicts[index] {
                    case .skip(let result):
                        try await take(call, result: result, delivered: false, step: number)
                        index += 1
                    case .run:
                        /// 这个调用的动作做没做(执行器返回过):做过之后出的错,配对时如实写「已执行,结果没记进会话日志」
                        var executed = false
                        var milliseconds: Int64?
                        do {
                            let result = try await perform(call, step: number, at: index, hasSteer: hasSteer, executed: &executed,
                                                           session: session, turn: turn, milliseconds: &milliseconds)
                            try await take(call, result: result, delivered: executed, step: number, milliseconds: milliseconds)
                            if executed { lastToolOK = result.ok }
                            try await stopIfCancelled()
                        } catch {
                            throw await aborting(error, failed: call, executed: executed, beside: false)
                        }
                        index += 1
                    case .runTogether:
                        var batch: [(call: ToolCall, index: Int)] = []
                        while index < stepCalls.count, case .runTogether = verdicts[index] {
                            batch.append((stepCalls[index], index))
                            index += 1
                        }
                        try await together(batch, step: number)
                    }
                }
                lastOutcomes = stepOutcomes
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

        /// 被打断时已经说出的文字先入账(ADR-0026 4.3):只含文字、不带调用,带「被打断」标记——
        /// 下一次请求模型能看到自己说到哪,重启回填后窗口与日志一致。模型看到的就是那半句文字本身,不另加说明。
        /// 一个字都没说出来的记一次没产出消息的尝试。
        func settleInterrupted(_ spoken: String, reply: Replied, stream: [AssistantStreamRecord], step number: Int) async throws {
            guard !spoken.isEmpty else {
                try? recordAttempt(step: number, stream: stream)
                return
            }
            try? recordReply(AssistantMessage(text: spoken), step: number, usage: reply.usage, stream: stream, interrupted: true)
        }

        func checkCancellation() throws {
            do {
                try Task.checkCancellation()
            } catch {
                throw LoopAborted(reason: LoopAborted.interruptedReason, underlying: CancellationError())
            }
        }

        do {
            try await events.emit(RunDidStart(stepLimit: maxSteps))
            try put(.turnStart(TurnStartData(turn: turn)))
            try ensureSystemPrompt()
            for input in opening { try await admit(input) }

            var ended: LoopOutcome?
            var lastStep = 0
            steps: while allowsStep(after: lastStep) {
                try checkCancellation()
                lastStep += 1
                if case .turn(let outcome) = try await step(lastStep, wrapUp: nil) {
                    ended = outcome
                    break steps
                }
            }
            // 没有结局地走出循环,只可能是给了上限又走满了
            if ended == nil, let maxSteps {
                // 步数用尽:步边界上的收口仍算数(挪进挂钩之前,连着被拦的数在最后一步的末尾就数完了,先于到墙的结论)。
                // 只问这一次,不收插队格、不发请求——格里的留给运行器挪去排队
                let closing = try await events.emit(StepBoundary(step: maxSteps, stepLimit: maxSteps, previous: lastOutcomes,
                                                                 hasSteer: hasSteer, last: true))
                try await recordAdded(closing.added)
                if let ending = closing.ending {
                    ended = LoopOutcome(finalText: lastText, lastToolOK: lastToolOK, hitStepLimit: false,
                                        stuck: ending.stuck, boundaryEnding: ending, usage: usage, turn: turn, lastStep: lastStep)
                }
            }
            let done = ended ?? LoopOutcome(finalText: lastText, lastToolOK: lastToolOK, hitStepLimit: true, stuck: false,
                                            usage: usage, turn: turn, lastStep: lastStep)
            let reason: TurnEndReason
            if done.truncated {
                reason = .truncated
            } else if let ending = done.boundaryEnding {
                reason = ending.stuck ? .stuck : .hook
            } else {
                reason = done.hitStepLimit ? .stepLimit : .modelDone
            }

            // 一轮收尾(ADR-0026 第 6 节):挂钩能再发一次请求,一轮里循环只答应一次。
            // 收尾那一步不算进步数;收尾这一步模型出错就退回原来的结局,不因收尾而改变(挂钩在收尾这一步出错,
            // 照其余各步一样按出错收尾)
            let closing = try await events.emit(TurnWillEnd(reason: reason, step: lastStep))
            try await recordAdded(closing.added)
            var outcome = LoopOutcome(finalText: done.finalText, lastToolOK: done.lastToolOK, hitStepLimit: done.hitStepLimit,
                                      stuck: done.stuck, boundaryEnding: done.boundaryEnding, truncated: done.truncated,
                                      droppedCalls: done.droppedCalls, usage: usage, turn: turn, lastStep: lastStep)
            if let again = closing.again {
                do {
                    // 上一个步边界之后没有执行过调用:收尾那一步的步边界拿到的是空的(空转识别不重数上一批)
                    lastOutcomes = []
                    // 收场的原因照原来的(到墙、原地打转、挂钩收的口):收尾那一问只换收口的文字
                    if case .turn(let closed) = try await step((maxSteps ?? lastStep) + 1, wrapUp: again) {
                        outcome = LoopOutcome(finalText: closed.finalText, lastToolOK: done.lastToolOK, hitStepLimit: done.hitStepLimit,
                                              stuck: done.stuck, boundaryEnding: done.boundaryEnding, usage: usage, turn: turn,
                                              lastStep: lastStep)
                    }
                } catch let aborted as LoopAborted where aborted.reason == LoopAborted.modelErrorReason {}
            }
            try put(.turnEnd(TurnEndData(turn: turn, reason: Self.endReason(of: reason, ending: outcome.boundaryEnding))))
            try await events.emit(TurnDidEnd(outcome: outcome))
            try await events.emit(RunDidEnd(outcome: outcome, failure: nil))
            return outcome
        } catch {
            // 出错中止:这一步已经给没有结果的调用补了结果;这里记这一轮的收尾。
            let aborted = Self.aborted(error)
            _ = try? put(.turnEnd(TurnEndData(turn: turn, reason: Self.endReason(of: aborted))))
            // 运行结束照发(做完、到墙、被打断、出错都算);已经在出错了,这里的错不再往外传
            try? await events.emit(RunDidEnd(outcome: nil, failure: LoopRunFailure(reason: aborted.reason, error: aborted.underlying)))
            throw aborted
        }
    }

    /// 走完第 `step` 步之后,上限还容得下下一步(没设上限恒成立)
    private func allowsStep(after step: Int) -> Bool {
        maxSteps.map { step < $0 } ?? true
    }

    /// 切换期间保留(ADR-0033 第 11.8 节):还没改写的调用方按旧签名调循环,带一本旧账。新循环不维护账——这里给这一轮
    /// 开一场临时的独立会话去跑,交回的结局里旧账原样不动(记录器因此拿不到这一轮新入账的条目,戊块改写运行器时删)。
    public func run(_ conversation: Conversation, opening: [OpeningInput] = []) async throws -> LoopOutcome {
        let session = try SessionLog(id: "turn-\(UUID().uuidString)")
        do {
            var outcome = try await run(session, opening: opening)
            outcome.conversation = conversation
            return outcome
        } catch var aborted as LoopAborted {
            aborted.conversation = conversation
            throw aborted
        }
    }

    /// 正常收尾的原因 → 事件里的收尾原因(ADR-0033 第 11.3 节):步数用尽与原地打转是 Vela 自有的两种;
    /// 步边界上挂钩收的口记 `aborted{hook}`。
    static func endReason(of reason: TurnEndReason, ending: TurnEnding?) -> SessionCore.TurnEndReason {
        switch reason {
        case .modelDone: .completed
        case .stepLimit: .stepLimit
        case .stuck: .stuck
        case .truncated: .maxTokens
        case .hook: .aborted(reason: .hook(reason: ending?.reason ?? ""))
        }
    }

    /// 出错中止的原因 → 事件里的收尾原因:打断与放行被拒是 `aborted{user}`;模型、工具、挂钩出错是 `error`。
    static func endReason(of aborted: LoopAborted) -> SessionCore.TurnEndReason {
        switch aborted.reason {
        case LoopAborted.interruptedReason, LoopAborted.deniedReason:
            return .aborted(reason: .user)
        case LoopAborted.modelErrorReason, LoopAborted.toolErrorReason, LoopAborted.hookErrorReason:
            return .error(LlmFailure(message: aborted.reason, code: "UNKNOWN"))
        default:
            let hook = aborted.reason.hasPrefix(LoopAborted.hookErrorReason + ":")
            return .error(LlmFailure(message: aborted.reason, code: hook ? "HOOK_ERROR" : "UNKNOWN"))
        }
    }

    /// 一步里抛出来的错整理成交付形态:已经整理过的、打断、挂钩出错各有各的原因,其余按模型出错
    private static func aborted(_ error: any Error) -> LoopAborted {
        if let aborted = error as? LoopAborted { return aborted }
        if error is CancellationError { return LoopAborted(reason: LoopAborted.interruptedReason, underlying: error) }
        if let failure = error as? LoopHookFailure {
            return LoopAborted(reason: "\(LoopAborted.hookErrorReason):\(failure.hook)", underlying: failure.underlying)
        }
        return LoopAborted(reason: LoopAborted.modelErrorReason, underlying: error)
    }

    /// 这一步的调用 id 与日志里已有的(或同一步里前面的)重复:改写成「原 id_序号」,保证一场会话里各不相同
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
        return changed ? AssistantMessage(text: reply.text, calls: calls, reasoning: reply.reasoning) : reply
    }

    /// 每个调用对应的工具声明(ADR-0026 第 7 节):按名字查目录;查不到的(模型编出来的名字)按默认——要看、不能并行
    static func declarations(for calls: [ToolCall], in specs: [ToolSpec]) -> [CallDeclaration] {
        let byName = Dictionary(specs.map {
            ($0.name, CallDeclaration(needsFreshObservation: $0.needsFreshObservation, runsConcurrently: $0.runsConcurrently))
        }, uniquingKeysWith: { first, _ in first })
        return calls.map { byName[$0.name] ?? .unknown }
    }
}

extension AgentLoop {
    /// 一个调用的执行(不含结果入账):「调用执行前」→ 执行 → 「工具结果入账前」→ 「执行完」播报。
    /// 挂钩拦下的交回拦下的结果(没有送进执行器,日志里也没有这次调用)。其余的错原样抛,由调用处补配对。
    /// 送进执行器之前记一条 `tool/call`、过一个检查点(排不出去就不执行)。
    /// 同一步里同时跑的几个调用各调各的(ADR-0026 第 7 节):不碰历史,只往日志追加与播报
    func perform(_ call: ToolCall, step number: Int, at index: Int, hasSteer: Bool = false, executed: inout Bool,
                 session: SessionLog, turn: Int, milliseconds: inout Int64?) async throws -> ToolResult {
        let verdict = try await events.emit(CallWillExecute(step: number, index: index, call: call, hasSteer: hasSteer))
        if let refused = verdict.result { return refused }
        try Task.checkCancellation() // 执行前打断:本调用与同批余下都要配对(工单 13)
        try await events.emit(Executing(step: number, call: call))
        try session.append(.toolCall(ToolCallData(turn: turn, step: number, callId: call.id, name: call.name,
                                                  arguments: call.arguments.encoded())))
        try await checkpointPolicy?.beforeTopLevelToolExecution(session)
        let startedAt = Date()
        let came = ResultWillRecord(step: number, call: call, result: try await tools.execute(call))
        milliseconds = Int64(Date().timeIntervalSince(startedAt) * 1000)
        executed = true // 从这里起动作已经做了:再出错,配对的文字不能写「未执行」
        let result = came.amended(by: try await events.emit(came)).result
        try await events.emit(ToolFinished(call: call, result: result))
        return result
    }
}
