import Foundation

/// 真子进程(Foundation.Process),创建即启动。
/// - stdout / stderr 并发读,任一管道写满都不会卡住另一个;`mergeOutput` 时 stderr 并进 stdout(按写入顺序)。
/// - 每路只留尾部 `outputLimitBytes` 字节(回读只用尾部;`yes` 这类刷屏命令不会把内存吃光)。
/// - 标准输入是空设备:读 stdin 的命令立即读到结束,不会挂住、也碰不到启动 Vela 的终端。
/// - 终止发给整个进程组(Foundation 让子进程自成一组):shell 起的子孙进程一起收到;
///   `killGrace` 后整组 SIGKILL,忽略 TERM 的也不留,占着输出管道的读线程随之结束。
public final class SystemProcess: RunningProcess, @unchecked Sendable {
    public static let defaultKillGrace: Duration = .seconds(1)
    public static let defaultOutputLimitBytes = 1_000_000

    private let process: Process
    private let stdoutPipe: Pipe
    /// 合并输出时为 nil(没交给子进程的管道写端留在本进程,读它永远等不到 EOF)
    private let stderrPipe: Pipe?
    /// 退出通知:terminationHandler 里 signal(为什么不用 waitUntilExit 见 waitForExit)
    private let exited: DispatchSemaphore
    /// 信号发给它(整组)
    let group: ProcessGroup
    private let killGrace: Duration
    private let outputLimitBytes: Int

    public var processIdentifier: Int32 { process.processIdentifier }

    public init(
        executable: String,
        arguments: [String],
        currentDirectory: URL? = nil,
        environment: [String: String] = [:],
        mergeOutput: Bool = false,
        killGrace: Duration = SystemProcess.defaultKillGrace,
        outputLimitBytes: Int = SystemProcess.defaultOutputLimitBytes
    ) throws {
        let process = Process()
        let stdoutPipe = Pipe()
        let stderrPipe = mergeOutput ? nil : Pipe()
        let exited = DispatchSemaphore(value: 0)
        let exitMark = ExitMark()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.currentDirectoryURL = currentDirectory
        // 额外给的并进继承来的那一份;没有额外的就不设,照系统默认继承
        if !environment.isEmpty {
            process.environment = ProcessInfo.processInfo.environment.merging(environment) { _, new in new }
        }
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe ?? stdoutPipe
        // 起跑前装退出通知(装晚了会错过):通知与 waitUntilExit 走的是同一套收割,
        // 但 waitUntilExit 在满载并行下会偶发不返回(本仓 Whois 实测挂死 1.5h,2026-12-22 的
        // 沙箱测试又复现:EOF 都到了它也不醒),terminationHandler 没这个毛病
        process.terminationHandler = { _ in
            exitMark.set()
            exited.signal()
        }
        do {
            try process.run()
        } catch {
            throw ProcessRunError.launchFailed("\(executable): \(error.localizedDescription)")
        }
        self.process = process
        self.stdoutPipe = stdoutPipe
        self.stderrPipe = stderrPipe
        self.exited = exited
        self.group = ProcessGroup(leader: process.processIdentifier, leaderExit: exitMark)
        self.killGrace = killGrace
        self.outputLimitBytes = outputLimitBytes
    }

    public func waitForExit() async -> ProcessOutput {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async { [process, stdoutPipe, stderrPipe, outputLimitBytes, exited] in
                let stderr = DataBox()
                let group = DispatchGroup()
                if let stderrPipe {
                    DispatchQueue.global(qos: .utility).async(group: group) {
                        stderr.data = Self.readTail(of: stderrPipe.fileHandleForReading, limit: outputLimitBytes)
                    }
                }
                let stdout = Self.readTail(of: stdoutPipe.fileHandleForReading, limit: outputLimitBytes)
                group.wait()
                exited.wait()
                continuation.resume(returning: ProcessOutput(
                    exitCode: process.terminationStatus,
                    stdout: String(decoding: stdout, as: UTF8.self),
                    stderr: String(decoding: stderr.data, as: UTF8.self)
                ))
            }
        }
    }

    /// 整组 SIGTERM;`killGrace` 后整组 SIGKILL(组里没人了就是空操作)。
    public func terminate() {
        let group = group
        group.signal(SIGTERM)
        let graceNanos = Int(killGrace / .nanoseconds(1))
        DispatchQueue.global().asyncAfter(deadline: .now() + .nanoseconds(graceNanos)) {
            group.signal(SIGKILL)
        }
    }

    /// 读到 EOF,只留最后 `limit` 字节。
    private static func readTail(of handle: FileHandle, limit: Int) -> Data {
        var tail = Data()
        while case let chunk = handle.availableData, !chunk.isEmpty {
            tail.append(chunk)
            if tail.count > limit { tail.removeFirst(tail.count - limit) }
        }
        return tail
    }
}

/// 跨线程交接一段数据(写在 group 内、读在 group.wait() 之后,无并发访问)。
private final class DataBox: @unchecked Sendable {
    var data = Data()
}
