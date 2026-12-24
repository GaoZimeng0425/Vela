import AgentCore

/// 一次工具调用 → 任务卡上的一步:开始报一条、走完报一条,都带说明。旧任务补说明(`AgentSessions.taskStepFills`)走的也是这一份。
/// 说明与结果先抹密钥、再并成一行、最后截短——先截后抹的话,跨在截断处的半截密钥认不出来,会漏进事件库、卡上和手机
struct WorkerStepReport: Sendable {
    /// 抹密钥(`AgentSessions.redacted`,与会话记录落盘同一份)
    let redact: @Sendable (String) -> String
    /// 这个调用是不是放行规则当场拒的(命令太长、面板没法如实展示):没有跑过,算「未执行」
    var isRejected: @Sendable (String) -> Bool = { _ in false }

    func started(_ call: ToolCall) -> WorkerTaskProgress {
        .stepStarted(tool: ToolActivity.name(of: call), detail: detail(of: call), callID: call.id)
    }

    func finished(_ call: ToolCall, _ result: ToolResult) -> WorkerTaskProgress {
        let outcome = outcome(of: call, result)
        return .step(tool: ToolActivity.name(of: call), note: outcome.note, callID: call.id, detail: detail(of: call), ok: outcome.ok)
    }

    func detail(of call: ToolCall) -> String { ToolActivity.line(redact(ToolActivity.detail(of: call))) }

    func outcome(of call: ToolCall, _ result: ToolResult) -> (ok: Bool, note: String) {
        ToolActivity.outcome(of: call, ToolResult(ok: result.ok, detail: redact(result.detail), effect: result.effect),
                             rejected: !result.ok && isRejected(call.id))
    }

    /// 挂到这次运行的事件上。循环自己拦下的调用(一步只做一个动作、同参数重复、挂钩拦下)没有「执行中」「执行完」两种播报,
    /// 只在下一个步边界的 `previous` 里出现,从那里补报——不补的话卡上看不到它,也看不到为什么没做
    func mount(on events: LoopEvents, hook: String, progress: @escaping @MainActor (WorkerTaskProgress) -> Void) {
        events.on(hook) { (event: Executing) in await progress(started(event.call)) }
        events.on(hook) { (event: ToolFinished) in await progress(finished(event.call, event.result)) }
        events.on(hook) { (event: StepBoundary) -> StepDecision in
            for outcome in event.previous ?? [] where !outcome.delivered {
                await progress(finished(outcome.call, outcome.result))
            }
            return .noOpinion
        }
    }
}
