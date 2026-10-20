/// ProcessRunner — 有界地跑子进程(工单 20;run_shortcut 与 run_script 共用)。
/// 超时 / 会话被打断时立即返回并终止子进程,不等它真的退出——卡住的子进程不能把会话一起挂住。
public struct ProcessOutput: Sendable, Equatable {
    public let exitCode: Int32
    public let stdout: String
    public let stderr: String

    public init(exitCode: Int32, stdout: String, stderr: String) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
    }
}

public enum ProcessRunError: Error, Equatable, Sendable {
    case timedOut
    case launchFailed(String)
}

/// 一个已启动的子进程。真实现 `SystemProcess`;单测注入假实现。
public protocol RunningProcess: Sendable {
    /// 等它退出(可能永远不回来;有界等待用 `output(within:)`)。
    func waitForExit() async -> ProcessOutput
    /// 终止(幂等;已退出则无事)。
    func terminate()
}
