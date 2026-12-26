import Darwin
import Foundation
import ProcessRunner

/// 一个在跑的 `services` 进程:标准输入接一根一直开着、Vela 从不写的管道(关了就是让它停,或 Vela 没了),
/// 标准输出与标准错误都当日志。停它连它起的子孙一起收。
public final class PluginProcess: PluginRunning {
    /// 要起的东西:沙箱、环境变量由调用方备好
    public struct Command: Sendable, Equatable {
        /// 可执行文件的完整路径
        public let executable: String
        public let arguments: [String]
        /// 全部环境变量,不继承本进程的
        public let environment: [String: String]
        public let directory: URL

        public init(executable: String, arguments: [String], environment: [String: String], directory: URL) {
            self.executable = executable
            self.arguments = arguments
            self.environment = environment
            self.directory = directory
        }
    }

    /// 短时限收尾等多久再强杀
    public static let quickGrace: TimeInterval = 1

    private let process: StdioServerProcess

    public init(_ command: Command, onLine: @escaping @Sendable (String) -> Void,
                onExit: @escaping @Sendable (String) -> Void) throws {
        process = StdioServerProcess(onLine: onLine)
        do {
            _ = try process.start(
                command: command.executable, arguments: command.arguments, environment: command.environment,
                currentDirectory: command.directory, mergesOutput: true,
                onExit: { exit in onExit(exit.signal.map { "被信号 \($0) 终止" } ?? "退出了,退出码 \(exit.status)") })
        } catch ProcessRunError.launchFailed(let reason) {
            throw PluginLaunchError(reason)
        }
    }

    public var processID: pid_t { process.processID }

    /// 关掉单个插件:给它时间自己收尾(最多约 3.3 秒),还有子孙就整组强杀
    public func stop() async {
        await process.stop()
        process.killGroup()
    }

    /// 应用退出时一起收:关 stdin 与 SIGTERM 一起发,`quickGrace` 到了整组 SIGKILL。堵住调用线程
    public static func terminate(_ processes: [PluginProcess]) {
        processes.forEach { $0.process.terminate() }
        let deadline = Date().addingTimeInterval(quickGrace)
        while processes.contains(where: \.process.groupIsAlive), Date() < deadline {
            Thread.sleep(forTimeInterval: 0.02)
        }
        processes.forEach { $0.process.killGroup() }
    }
}
