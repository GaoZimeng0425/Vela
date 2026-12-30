import Foundation
import Synchronization

/// 真子进程(Foundation.Process),创建即启动。
/// - stdout / stderr 用事件读源并发读(`PipeTail`,照 `PipeLines` 的先例),任一管道写满都不会卡住另一个;
///   `mergeOutput` 时 stderr 并进 stdout(按写入顺序)。读不占线程:有数据系统叫一下,不占住。
/// - 每路只留尾部 `outputLimitBytes` 字节(回读只用尾部;`yes` 这类刷屏命令不会把内存吃光)。
/// - 标准输入是空设备:读 stdin 的命令立即读到结束,不会挂住、也碰不到启动 Vela 的终端。
/// - 终止发给整个进程组(Foundation 让子进程自成一组):shell 起的子孙进程一起收到;
///   `killGrace` 后整组 SIGKILL,忽略 TERM 的也不留,占着输出管道的读源随之收摊。
public final class SystemProcess: RunningProcess, @unchecked Sendable {
    public static let defaultKillGrace: Duration = .seconds(1)
    public static let defaultOutputLimitBytes = 1_000_000

    /// 退出码与两路输出的尾部,三样齐了换成结果;等待者都挂在它上面。
    /// 锁与退出记号包在一处,给退出通知、读源收摊的回调递着用(锁本身不可复制,引用一份数才好递)
    private final class Shared: Sendable {
        private struct State: Sendable {
            /// 读源起过了没有:第一个等的人来了才起(没人等时不收集输出,与过去的做法一致)
            var readingStarted = false
            var exitCode: Int32?
            /// 两路都到 EOF 才有的值(nil = 这一路还没到头)
            var stdout: Data?
            var stderr: Data?
            /// 存下的结果:先退出后等的、并发多个等待者,人人同一份
            var result: ProcessOutput?
            var waiters: [CheckedContinuation<ProcessOutput, Never>] = []
        }

        /// 退出通知:terminationHandler 里立起来,之后不再放下(为什么不用 waitUntilExit 见 init 里的注释)
        let mark = ExitMark()
        private let state = Mutex(State())

        /// 进程退出了(terminationHandler,系统在收割时调):记下退出码,三样齐了就放行等待者
        func didExit(_ status: Int32) {
            mark.set()
            state.withLock { $0.exitCode = status }
            deliver()
        }

        func markStdout(_ tail: Data) {
            state.withLock { $0.stdout = tail }
            deliver()
        }

        /// 合并输出时没有第二路可读,一开始就到头(空)
        func markStderrEmpty() {
            state.withLock { $0.stderr = Data() }
            deliver()
        }

        func markStderr(_ tail: Data) {
            state.withLock { $0.stderr = tail }
            deliver()
        }

        /// 第一个等的人来了才起读源;已经收场的(退出后等)不用起
        func shouldStartReading() -> Bool {
            state.withLock { state -> Bool in
                guard state.result == nil, !state.readingStarted else { return false }
                state.readingStarted = true
                return true
            }
        }

        /// 挂上等待者;已经收场了就立刻拿走结果
        func attach(_ continuation: CheckedContinuation<ProcessOutput, Never>) -> ProcessOutput? {
            state.withLock { state -> ProcessOutput? in
                if let result = state.result { return result }
                state.waiters.append(continuation)
                return nil
            }
        }

        /// 退出码、两路尾部三样齐了:存下结果、放行全部等待者。退出通知与读源收摊都会叫它,谁先齐谁触发,只走一次
        private func deliver() {
            let delivery = state.withLock { state -> (output: ProcessOutput, waiters: [CheckedContinuation<ProcessOutput, Never>])? in
                guard state.result == nil,
                      let exitCode = state.exitCode, let stdout = state.stdout, let stderr = state.stderr else { return nil }
                let output = ProcessOutput(
                    exitCode: exitCode,
                    stdout: String(decoding: stdout, as: UTF8.self),
                    stderr: String(decoding: stderr, as: UTF8.self))
                state.result = output
                let waiters = state.waiters
                state.waiters = []
                return (output, waiters)
            }
            guard let delivery else { return }
            delivery.waiters.forEach { $0.resume(returning: delivery.output) }
        }
    }

    private let process: Process
    private let stdoutPipe: Pipe
    /// 合并输出时为 nil(没交给子进程的管道写端留在本进程,读它永远等不到 EOF)
    private let stderrPipe: Pipe?
    private let shared: Shared
    /// 信号发给它(整组)
    let group: ProcessGroup
    private let killGrace: Duration
    /// 宽限后强制结束的计时排过了没有(单次闸,terminate 反复调只排一回)
    private let killScheduled = Atomic(false)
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
        let shared = Shared()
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
        // 沙箱测试又复现:EOF 都到了它也不醒),terminationHandler 没这个毛病。
        // handler 只攥 shared、不攥 self(全部存储属性要等起来成功才齐得拢):self 没了也照立记号,
        // 名册里的 ProcessGroup 还要靠它认进程号有没有换主人
        process.terminationHandler = { finished in
            shared.didExit(finished.terminationStatus)
        }
        do {
            try process.run()
        } catch {
            throw ProcessRunError.launchFailed("\(executable): \(error.localizedDescription)")
        }
        self.process = process
        self.stdoutPipe = stdoutPipe
        self.stderrPipe = stderrPipe
        self.shared = shared
        self.group = ProcessGroup(leader: process.processIdentifier, leaderExit: shared.mark)
        self.killGrace = killGrace
        self.outputLimitBytes = outputLimitBytes
    }

    /// 等它退出(可能永远不回来;有界等待用 `output(within:)`):挂上续体就返回,不排任何线程,
    /// 由退出通知或读源收摊放行。「进程退出且两路都到 EOF」才回——子孙进程攥着写端不放时照旧不回,
    /// 由有界等待终止收场。先退出后等、并发多个等待者:都拿到同一份结果
    public func waitForExit() async -> ProcessOutput {
        if shared.shouldStartReading() { startReading() }
        return await withCheckedContinuation { (continuation: CheckedContinuation<ProcessOutput, Never>) in
            if let early = shared.attach(continuation) { continuation.resume(returning: early) }
        }
    }

    /// 起读源;每路一条自己的串行队列,两路并发读,谁都不会被另一路写满卡住
    private func startReading() {
        let shared = shared
        PipeTail.read(stdoutPipe.fileHandleForReading, limit: outputLimitBytes) { shared.markStdout($0) }
        if let stderrPipe {
            PipeTail.read(stderrPipe.fileHandleForReading, limit: outputLimitBytes) { shared.markStderr($0) }
        } else {
            shared.markStderrEmpty()
        }
    }

    /// 整组 SIGTERM;`killGrace` 后整组强制结束(SIGKILL,组里没人了就是空操作)。
    /// 宽限后强制结束的计时走一条短命的专用线程(`Thread.detachNewThread`),不排共享线程池:池被原地等待占满时
    /// (2026-12-29 全量测试,几十个子进程同时被等退出),排上去的活一直轮不到,到点的这一下发不出去。
    /// 计时只排一次(单次闸):反复调 `terminate()`(轮询、重发终止)每次照发 SIGTERM,但不堆一串等宽限的线程。
    /// 线程活 `killGrace` 加发信号的一瞬
    public func terminate() {
        let group = group
        group.signal(SIGTERM)
        guard !killScheduled.exchange(true, ordering: .acquiringAndReleasing) else { return }
        let graceNanos = Int(killGrace / .nanoseconds(1))
        Thread.detachNewThread {
            Thread.sleep(forTimeInterval: Double(graceNanos) / 1_000_000_000)
            group.signal(SIGKILL)
        }
    }
}
