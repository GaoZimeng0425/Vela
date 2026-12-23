import AgentCore
import Foundation

/// stop_script:停掉一条放后台的命令(run_script 的 `background`)和它起的子进程(同一个进程组的);别的后台命令照跑。
/// 不过门控:登记处(`BackgroundScripts`)里只有这次运行自己起的命令,停它们与运行结束时一起终止是同一件事,没有多出权限。
/// 已经跑完的不算停成,照 wait_script 的写法给结果。
/// 不和别的调用同时跑(默认):同一步里写「先等一会儿、再停」的,停要排在等的后面
public struct StopScriptTool: AgentTool {
    public let name = "stop_script"
    public let description = "停掉一条放后台的命令(run_script 的 background)和它起的子进程;别的后台命令照跑。子进程自己另立了进程组的(setsid、setpgrp 之类)停不到,会接着跑。用在它不用再跑了的时候:跑错了、太久、结果已经够用。已经跑完的不受影响,直接给出它的退出码与输出末尾。"
    public let parameters = [
        ToolParam(type: "string", name: "job", description: "要停的后台命令的任务号,照 run_script 放后台时返回的写(如 job-1)"),
    ]
    public let needsFreshObservation = false

    public init() {}

    public func execute(_ call: ToolCall) async -> ToolResult {
        guard let job = BackgroundJobReply.job(in: call) else { return .failure("stop_script 缺少任务号") }
        guard let scripts = BackgroundScripts.current else {
            return ToolResult(effect: .rejected, detail: "这次任务没有放后台的命令,没有可停的")
        }
        switch await scripts.stop(job) {
        case .stopped(let after):
            return ToolResult(effect: .confirmed, detail: "已停掉 \(job)(跑了 \(BackgroundJobReply.spelled(after)))。"
                + "它做到哪一步说不准,可能已经改了一部分东西;输出没有留下")
        case .alreadyStopped(let after):
            return ToolResult(effect: .confirmed, detail: "\(job) 早先已经停掉了(当时跑了 \(BackgroundJobReply.spelled(after))),这次没有再做什么")
        case .finished(let exitCode, let output):
            return ToolResult(effect: .confirmed, detail: "\(job) 已经跑完了,没有可停的。\n"
                + RunScriptTool.report(exitCode: exitCode, output: output))
        case .failed(let reason):
            return BackgroundJobReply.broken(reason)
        case .unknown:
            return BackgroundJobReply.unknown(job)
        }
    }
}
