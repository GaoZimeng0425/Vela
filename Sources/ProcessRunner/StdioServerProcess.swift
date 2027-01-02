import Darwin
import Foundation

/// 一个常驻的子进程(本地 MCP server:ADR-0018 第 2 条;插件的 `services`:ADR-0045):Foundation 的 Process 拉起,三路管道。
/// server 的 stdout、stdin 交给 SDK 的 StdioTransport,这里只管拉起、收尾与 stderr;
/// stderr 逐行收进环形缓冲,出事时带着最后几行报上去(全量不进日志:有的 server 一启动就刷几百行)。
///
/// 两个实测事实(macOS 27,2026-12-17):
/// - `run()` 之后系统已经把本进程里子端那三个描述符关了:子进程一退,读端收得到 EOF(SDK 的读循环靠它收尾);
///   但再碰 `pipe.fileHandleForWriting` 会抛 ObjC 异常,Swift 接不住——所以拉起前先把父进程这一侧的句柄取出来
/// - 读端关了以后再写,SIGPIPE 会把整个进程杀掉(探针的退出码是 141)。server 死掉后 SDK 的传输再写它的 stdin 就是这条路,
///   所以拉起第一个进程时把 SIGPIPE 设成忽略:写失败变成错误返回,由会话层按「server 已退出」处理
public final class StdioServerProcess: @unchecked Sendable {
    public struct Endpoints: Sendable {
        /// server 的输出(本进程读它)
        public let output: FileHandle
        /// server 的输入(本进程往它写)
        public let input: FileHandle
    }

    public struct Exit: Sendable, Equatable {
        /// 退出码;被信号终止时是信号号(Process 的 terminationStatus 两种情况都是它)
        public let status: Int32
        /// 被信号终止时的信号号,正常退出为 nil
        public let signal: Int32?
    }

    /// stderr 留多少行
    static let keptLines = 30
    /// 单行最多留多少字
    static let lineLimit = 400
    /// 进程退出后最多等 stderr 这么久(读不全就不管了:可能是子孙进程握着写端不放)
    static let stderrDrain = Duration.milliseconds(500)

    private let lock = NSLock()
    /// 拉起后一直攥着 Process:进程活着期间对象不能先被释放
    private var launched: Process?
    private var input: FileHandle?
    private var exit: Exit?
    /// 信号发给谁:Foundation 让子进程自成一组 → 负的组号(整组,shell 起的子孙进程一起收到);否则只发给它本身
    private var signalTarget: pid_t = 0
    /// 整组(连子孙):组长退了也还能收
    private var group: ProcessGroup?
    private let leaderExit = ExitMark()
    private let onLine: (@Sendable (String) -> Void)?
    private var stderrLines: [String] = []
    private var stderrDropped = 0
    private var stderrTask: Task<Void, Never>?

    /// `onLine`:每读到一行日志调一次
    public init(onLine: (@Sendable (String) -> Void)? = nil) {
        self.onLine = onLine
    }

    /// 进程号;没拉起为 0
    public var processID: pid_t { lock.withLock { launched?.processIdentifier ?? 0 } }

    /// 进程退了没有
    public var hasExited: Bool { lock.withLock { exit != nil } }

    public var exitValue: Exit? { lock.withLock { exit } }

    /// 拉起。`command` 要是可执行文件的完整路径(由调用方先解析好)。
    /// `onExit`:进程退出、stderr 也读完之后调(系统线程上起的任务里调;本进程自己收尾时也会调)——拉起之前就挂好,秒退的进程才不会漏通知
    /// `mergesOutput`:stdout 不是协议通道(插件),和 stderr 一起当日志读;这时返回的 `output` 读不到东西
    public func start(command: String, arguments: [String], environment: [String: String], currentDirectory: URL?,
                      mergesOutput: Bool = false, onExit: @escaping @Sendable (Exit) -> Void) throws -> Endpoints {
        signal(SIGPIPE, SIG_IGN)
        let process = Process()
        let toServer = Pipe(), fromServer = Pipe(), toUs = Pipe()
        process.executableURL = URL(fileURLWithPath: command)
        process.arguments = arguments
        process.environment = environment
        process.currentDirectoryURL = currentDirectory
        process.standardInput = toServer
        process.standardOutput = mergesOutput ? toUs : fromServer
        process.standardError = toUs
        do {
            try process.run()
        } catch {
            throw ProcessRunError.launchFailed("拉不起 \(command):\(error.localizedDescription)")
        }
        // 拉起后再取子端的句柄会抛异常,这里只取父进程这一侧的
        let endpoints = Endpoints(output: fromServer.fileHandleForReading, input: toServer.fileHandleForWriting)
        let errors = toUs.fileHandleForReading
        let pid = process.processIdentifier
        let target: pid_t = getpgid(pid) == pid ? -pid : pid
        lock.withLock {
            launched = process
            self.input = endpoints.input
            signalTarget = target
            group = ProcessGroup(leader: pid, leaderExit: leaderExit)
        }
        process.terminationHandler = { [weak self] process in
            let signalled = process.terminationReason == .uncaughtSignal
            let exit = Exit(status: process.terminationStatus, signal: signalled ? process.terminationStatus : nil)
            self?.leaderExit.set()
            guard let self, self.record(exit) else { return }
            // 进程一退这个回调就来了,stderr 多半还没读完:读完再通知,出事的说明里才有最后几行
            Task.detached(priority: .utility) {
                await self.waitForStderr(for: Self.stderrDrain)
                onExit(exit)
            }
        }
        // stderr 读到 EOF 为止(子进程退出后系统关了写端)
        let (ended, finish) = AsyncStream.makeStream(of: Never.self)
        stderrTask = Task.detached(priority: .utility) {
            for await _ in ended {}
        }
        PipeLines.read(errors, characters: Self.lineLimit,
                       onLine: { [weak self] in self?.append($0) },
                       onEnd: { finish.finish() })
        return endpoints
    }

    /// stdout 是一行一条消息的协议时,按行读到 EOF。一行太长会截断(解不开,由调用方当坏消息处理),不无限占内存
    public static func readLines(_ output: FileHandle, onLine: @escaping @Sendable (String) -> Void,
                                 onEnd: @escaping @Sendable () -> Void) {
        PipeLines.read(output, characters: messageLimit, onLine: onLine, onEnd: onEnd)
    }

    /// 一条协议消息最多多少字
    private static let messageLimit = 16 * 1024 * 1024

    /// 收尾:先关 stdin(server 读到 EOF 多半自己退)→ 等一小会 → 整组 SIGTERM → 再等 → 整组 SIGKILL。
    /// 已经退了的什么都不发
    public func stop() async {
        let input = lock.withLock { self.input }
        try? input?.close()
        lock.withLock { self.input = nil }
        if await waitForExit(for: .milliseconds(300)) != nil { return }
        signalGroup(SIGTERM)
        if await waitForExit(for: .seconds(2)) != nil { return }
        signalGroup(SIGKILL)
        _ = await waitForExit(for: .seconds(1))
        await waitForStderr(for: Self.stderrDrain)
    }

    /// `stop()` 之后组里还剩的(它放到后台、没另立进程组的):整组 SIGTERM,最多等 `grace`,还在的 SIGKILL
    public func reapGroup(grace: Duration = .seconds(1)) async {
        guard groupIsAlive else { return }
        lock.withLock { group }?.signal(SIGTERM)
        let deadline = ContinuousClock.now + grace
        while groupIsAlive, ContinuousClock.now < deadline {
            // 调用方被取消时睡不着:不空转,直接强杀
            guard (try? await Task.sleep(for: .milliseconds(25))) != nil else { break }
        }
        killGroup()
    }

    /// 短时限的收尾(插件:退出时外层只等得起一两秒):关 stdin 与整组 SIGTERM 一起发,不等。随后用 `groupIsAlive`、`killGroup`
    public func terminate() {
        let input = lock.withLock {
            defer { self.input = nil }
            return self.input
        }
        try? input?.close()
        lock.withLock { group }?.signal(SIGTERM)
    }

    /// 组里还有没有活着的(组长或它起的子孙)
    public var groupIsAlive: Bool { lock.withLock { group }?.isAlive ?? false }

    public func killGroup() {
        lock.withLock { group }?.signal(SIGKILL)
    }

    /// 等 stderr 读完(进程退出后写端就关了,读到 EOF 就完),最多等 `timeout`
    public func waitForStderr(for timeout: Duration) async {
        guard let task = lock.withLock({ stderrTask }) else { return }
        _ = await task.value(within: timeout)
    }

    /// stderr 的最后几行
    public func stderrTail(_ limit: Int = 20) -> [String] {
        lock.withLock { Array(stderrLines.suffix(limit)) }
    }

    /// 退出前 stderr 攒下了多少行没留(只留最后几行)
    public var stderrOverflow: Int { lock.withLock { stderrDropped } }

    /// 给整个进程组发信号(已退出就不发:进程号可能已经被别的进程用上)
    private func signalGroup(_ signal: Int32) {
        let target = lock.withLock { exit == nil ? signalTarget : 0 }
        guard target != 0 else { return }
        Darwin.kill(target, signal)
    }

    /// 等到退出或超时;返回退出状态(超时为 nil)
    private func waitForExit(for timeout: Duration) async -> Exit? {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        while clock.now < deadline {
            if let exit = exitValue { return exit }
            try? await Task.sleep(for: .milliseconds(25))
        }
        return exitValue
    }

    private func append(_ kept: String) {
        onLine?(kept)
        lock.withLock {
            stderrLines.append(kept)
            if stderrLines.count > Self.keptLines {
                stderrDropped += stderrLines.count - Self.keptLines
                stderrLines.removeFirst(stderrLines.count - Self.keptLines)
            }
        }
    }

    /// 记下退出状态;是第一次记才返回 true
    private func record(_ exit: Exit) -> Bool {
        lock.withLock {
            guard self.exit == nil else { return false }
            self.exit = exit
            return true
        }
    }
}
