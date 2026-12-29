import Foundation

/// 一次运行里放后台跑的命令(run_script 的 `background`):起完就回来,之后再来取结果。
/// 起因是真实任务里的两处空等(2026-12-21 量 12-14 到 12-18 的 46 场会话记录):超过 120 秒上限的命令被杀掉、
/// 换个写法再来(一件任务里 7 次,约 13 分钟);模型为了等后台的活用 `sleep 100` 轮询(6 次,约 9 分钟)。
/// 有了它,长命令放后台跑到完为止,取结果用 wait_script,不用再跑了用 stop_script 停掉。
///
/// 按运行隔离,与 `TaskTarget` 同一个做法:干活 Agent 把整次运行包进 `BackgroundScripts.$current.withValue(…)`,
/// 运行结束(完成、失败、被停都一样)时调 `terminateAll()`——半路停下的命令不知道做到了哪一步,不能替用户接着跑;
/// 要留一个一直跑的服务(开发服务器之类),模型照旧用 `nohup … &` 自己放,不走这里。
/// 没包的运行里 current 为 nil:那时 run_script 放不了后台。
public protocol BackgroundScripting: Sendable {
    /// 起一条后台命令,立刻返回任务号(同一次运行里唯一,wait_script 按它取结果)。
    /// 起不成的(shell 起不来)不在这里报:第一次取结果时才看得到
    /// `writeFolders`:这条命令申请并经放行、要在沙箱里放开写的目录
    func start(_ command: String, writeFolders: [String]) async -> String
    /// 等一条后台命令出结果,最多 `timeout`;到点还没完就回来,命令照跑、不终止
    func wait(_ job: String, for timeout: Duration) async -> BackgroundScriptOutcome
    /// 停掉这次运行起的某一条(连同它起的子进程),别的照跑;已经不在跑的不动,照实说它是怎么收场的。幂等
    func stop(_ job: String) async -> BackgroundScriptStop
    /// 终止这次运行起的、还在跑的后台命令(已结束的不动);幂等
    func terminateAll() async
}

extension BackgroundScripting {
    public func start(_ command: String) async -> String { await start(command, writeFolders: []) }
}

/// 取后台命令结果的情形。
public enum BackgroundScriptOutcome: Sendable, Equatable {
    /// 跑完了:退出码 + 输出(stdout / stderr 按写入顺序合并;退出码不论成败都算跑完,交给模型判断)
    case finished(exitCode: Int32, output: String)
    /// 没跑完就断了:运行结束(完成、失败、被停止)时被终止,或 shell 起不来
    case failed(String)
    /// 被 stop_script 停掉的;`after` 是停的时候已经跑了多久
    case stopped(after: Duration)
    /// 等到上限还没完(已跑了多久一并给)
    case stillRunning(elapsed: Duration)
    /// 没有这个任务号(不是这次运行起的,或写错了)
    case unknown
}

/// 停一条后台命令的情形。只有 `stopped` 是这一次停掉的,其余都是「没有可停的」。
public enum BackgroundScriptStop: Sendable, Equatable {
    /// 这一次停掉了;`after` 是它已经跑了多久。做到哪一步说不准
    case stopped(after: Duration)
    /// 早先已经停过了,这次什么也没做;`after` 照第一次停的时候算
    case alreadyStopped(after: Duration)
    /// 停之前(或停的同时)它已经跑完了:以实际结果为准
    case finished(exitCode: Int32, output: String)
    /// 停之前它已经断了:shell 起不来,或运行结束时被终止
    case failed(String)
    /// 没有这个任务号(不是这次运行起的,或写错了)
    case unknown
}

/// 当前运行的后台命令登记处(nil = 不在能放后台的运行里)
public enum BackgroundScripts {
    @TaskLocal public static var current: (any BackgroundScripting)?
}
