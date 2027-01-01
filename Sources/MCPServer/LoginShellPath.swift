import Darwin
import Foundation

// MARK: - 登录 shell 的 PATH

/// 在登录 shell 的 PATH 里找命令(同 run_script:`$SHELL -l -c`,拿到 Homebrew 等的 PATH)。
/// 从 Finder 启动的 app 没有 shell 里配的 PATH,按名字找 npx、uvx 多半找不到。登录 shell 只问一次(最多等 5 秒),之后沿用;
/// 问不到就只用 app 自己的 PATH
public struct LoginShellPath: Sendable {
    /// 组装根用的那一份(进程里只问一次登录 shell)
    public static let shared = LoginShellPath()

    /// 问到的 PATH(let 的引用类型,锁保护)
    private let cache = PathCache()

    public init() {}

    public func resolve(_ command: String, environment: [String: String]) async throws -> String {
        if command.contains("/") {
            guard FileManager.default.isExecutableFile(atPath: command) else {
                throw MCPClientError.commandNotFound(command, searched: "它不是可执行文件")
            }
            return command
        }
        let home = environment["HOME"] ?? ""
        let path = await searchPath(environment)
        let directories = path.split(separator: ":").map { directory -> String in
            switch directory {
            case "~": home
            case let expanded where expanded.hasPrefix("~/"): home + "/" + expanded.dropFirst(2)
            default: String(directory)
            }
        }
        for directory in directories where FileManager.default.isExecutableFile(atPath: directory + "/" + command) {
            return directory + "/" + command
        }
        let shown = directories.joined(separator: ":")
        throw MCPClientError.commandNotFound(command, searched: shown.count > 200 ? String(shown.prefix(200)) + "…" : shown)
    }

    /// 提前问一次登录 shell:第一次拉本地 server 时不用现等
    public func prewarm(environment: [String: String] = ProcessInfo.processInfo.environment) async {
        _ = await path(inheriting: environment)
    }

    /// 给本地 server 进程用的 PATH:登录 shell 的 PATH,后面接上 app 自己的(可以当 `MCPClient.Options.searchPath` 传进去)。
    /// 登录脚本卡住(等着交互、联网)不等它:最多 5 秒,到点只用 app 自己的 PATH
    public func path(inheriting environment: [String: String]) async -> String {
        if let cached = cache.get() { return cached }
        let fromShell = (try? await withTimeout({ try await Self.shellPath(environment) }, within: .seconds(5))) ?? ""
        let inherited = environment["PATH"] ?? ""
        let path = ([fromShell, inherited].filter { !$0.isEmpty } + Self.userFolders(environment)).joined(separator: ":")
        cache.set(path)
        return path
    }

    /// 装命令行工具常落的几处,排在最后找:它们的安装程序多把 PATH 写进 .zshrc,登录 shell(不交互)读不到
    private static func userFolders(_ environment: [String: String]) -> [String] {
        guard let home = environment["HOME"], !home.isEmpty else { return [] }
        return [".bun/bin", ".local/bin", ".opencode/bin"].map { home + "/" + $0 }
    }

    func searchPath(_ environment: [String: String]) async -> String { await path(inheriting: environment) }

    private final class PathCache: @unchecked Sendable {
        private let lock = NSLock()
        private var value: String?
        func get() -> String? { lock.withLock { value } }
        func set(_ newValue: String) { lock.withLock { value = newValue } }
    }

    /// 问登录 shell 要 PATH。stdout 的阻塞读放到 GCD 的线程上,不占协作线程;外面不等了(超时、调用方被停止)
    /// 就把那个 shell 杀掉,读随之读到 EOF 收尾,不留进程也不留线程
    private static func shellPath(_ environment: [String: String]) async throws -> String {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: environment["SHELL"] ?? "/bin/zsh")
        process.arguments = ["-l", "-c", #"printf %s "$PATH""#]
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        try process.run()
        // 拉起后只取父进程这一侧的句柄(子端的系统已经关了)
        let reading = output.fileHandleForReading
        let pid = process.processIdentifier
        // Foundation 让子进程自成一组:整组杀,登录脚本里正在跑的命令(卡住的 curl、交互的程序)一起收
        let group: pid_t = getpgid(pid) == pid ? -pid : pid
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<String, Never>) in
                DispatchQueue.global(qos: .utility).async {
                    let data = reading.readDataToEndOfFile()
                    continuation.resume(returning: String(decoding: data, as: UTF8.self)
                        .trimmingCharacters(in: .whitespacesAndNewlines))
                }
            }
        } onCancel: {
            kill(group, SIGKILL)
        }
    }
}
