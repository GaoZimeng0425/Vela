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
    /// 日志刚追加了一条(每次追加都报,含中止补配对;会话记录逐条落盘的来源,ADR-0020)
    case appended(ConversationItem)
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
}

/// 全仓唯一的 Agent 循环:观察 → 决策 → 执行 → 回喂,直到模型不再调用工具或步数用尽。
/// 门控、界面、模型选择都不在这里——分别由执行器装饰、事件回调、LanguageModel 实现承担。
public struct AgentLoop: Sendable {
    private let model: any LanguageModel
    private let tools: any ToolExecuting
    private let sensors: any Sensing
    private let system: String
    /// 循环步数上限(默认 30,2026-11-05 由 5 调大:每步只放一个动作,5 步不够真实任务;
    /// 收口以打断+门控为主,墙只作保险丝)
    private let maxSteps: Int
    /// 一轮最多执行几个调用(默认 1):GUI 动作每一步都应基于最新观察;
    /// 也堵住「同批里先切前台、门控读到的还是旧 app」的检查-执行错位(评审 H1)
    private let maxCallsPerTurn: Int
    /// 会话级已知事实(状态块):每轮现画 <vela:ctx> 经 runtimeContext 沉到请求尾部,不进历史;nil = 无状态块。
    private let context: ContextState?

    public init(
        model: any LanguageModel, tools: any ToolExecuting, sensors: any Sensing, system: String,
        maxSteps: Int = 30, maxCallsPerTurn: Int = 1, context: ContextState? = nil
    ) {
        self.model = model
        self.tools = tools
        self.sensors = sensors
        self.system = system
        self.maxSteps = max(1, maxSteps)
        self.maxCallsPerTurn = max(1, maxCallsPerTurn)
        self.context = context
    }

    /// - Throws: 模型错误、`CancellationError`、执行器的中止错误(如 `GateDenied`)
    public func run(
        _ conversation: Conversation,
        onEvent: @escaping @Sendable (LoopEvent) async -> Void = { _ in }
    ) async throws -> LoopOutcome {
        var log = conversation
        var lastToolOK = true
        var lastText = ""
        func record(_ item: ConversationItem) async {
            log.append(item)
            await onEvent(.appended(item))
        }
        /// 同批余下未执行的调用补配对「已取消:会话被打断」(工单 13)。
        func recordCancelled(_ calls: [ToolCall], after index: Int) async {
            guard index + 1 < calls.count else { return }
            for call in calls[(index + 1)...] {
                await record(.toolResult(callID: call.id, name: call.name, result: .failure("已取消:会话被打断")))
            }
        }

        for step in 1...maxSteps {
            do {
                try Task.checkCancellation()
            } catch {
                throw LoopAborted(conversation: log, reason: "打断", underlying: CancellationError())
            }
            await onEvent(.thinking(step: step))
            await record(.observation(await sensors.observe()))

            let reply: AssistantMessage
            do {
                // 状态块每轮现画(永远新鲜、永远一份),经 runtimeContext 沉到请求尾部——
                // 供应商前缀缓存(GLM 隐式自动)按公共前缀匹配,易变内容绝不进 system
                let ctx = await context?.render() ?? ""
                reply = try await ask(ModelRequest(system: system, items: log.compactedForModel(), tools: tools.specs,
                                                   runtimeContext: ctx.isEmpty ? nil : ctx), onEvent)
            } catch is CancellationError {
                throw LoopAborted(conversation: log, reason: "打断", underlying: CancellationError())
            }
            await record(.assistant(reply))
            lastText = reply.text
            guard !reply.calls.isEmpty else {
                return LoopOutcome(conversation: log, finalText: reply.text, lastToolOK: lastToolOK, hitStepLimit: false)
            }

            var blocked = false
            for (index, call) in reply.calls.enumerated() {
                // 协议要求每个调用都有结果;超出单轮上限或前一个失败的,回「未执行」
                guard index < maxCallsPerTurn else {
                    await record(.toolResult(callID: call.id, name: call.name,
                                           result: .failure("未执行:一次只执行一个动作,请根据最新屏幕观察重新决定")))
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
                }
            }
        }
        return LoopOutcome(conversation: log, finalText: lastText, lastToolOK: lastToolOK, hitStepLimit: true)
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
}
