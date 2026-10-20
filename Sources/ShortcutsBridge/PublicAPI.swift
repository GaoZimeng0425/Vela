import Foundation
import ProcessRunner

/// ShortcutsBridge — macOS 快捷指令桥(/usr/bin/shortcuts CLI 封装)。
/// 让"运行系统快捷指令"成为菜单/语音可触发的动作(M2 接入 AgentTool 目录后
/// 即为 `run_shortcut` 工具的实现底座)。
public enum ShortcutsError: Error, Sendable, Equatable, CustomStringConvertible {
    case listFailed(reason: String)
    case runFailed(name: String, reason: String)
    case timedOut(name: String)

    public var description: String {
        switch self {
        case .listFailed(let reason):
            return "快捷指令列表获取失败:\(reason)"
        case .runFailed(let name, let reason):
            return "「\(name)」运行失败:\(reason)"
        case .timedOut(let name):
            return "「\(name)」超时未结束"
        }
    }
}

public protocol ShortcutsRunning: Sendable {
    /// 全部快捷指令名(每行一个,含文件夹名——运行文件夹会报错,由调用方处理)
    func listNames() async throws -> [String]
    /// 运行;input 非空时作为快捷指令输入;返回 stdout(通常为空)
    func run(name: String, input: String?) async throws -> String
}

/// 启动一个 `shortcuts` 子进程(参数即 CLI 参数)。真实现 spawn /usr/bin/shortcuts;测试注入假子进程。
public typealias ShortcutsLaunching = @Sendable ([String]) throws -> any RunningProcess

/// CLI 封装:list / run -i input,有界运行(run 默认 30s,list 10s):超时或会话被打断立即结束并终止子进程(工单 20)。
public final class CLIShortcutsRunner: ShortcutsRunning, Sendable {
    private let launch: ShortcutsLaunching
    private let runTimeout: Duration
    private let listTimeout: Duration

    public static let executablePath = "/usr/bin/shortcuts"

    /// 真启动器:spawn `shortcuts` CLI。
    public static let systemLaunch: ShortcutsLaunching = {
        try SystemProcess(executable: executablePath, arguments: $0)
    }

    public init(
        launch: @escaping ShortcutsLaunching = CLIShortcutsRunner.systemLaunch,
        runTimeout: Duration = .seconds(30),
        listTimeout: Duration = .seconds(10)
    ) {
        self.launch = launch
        self.runTimeout = runTimeout
        self.listTimeout = listTimeout
    }

    public func listNames() async throws -> [String] {
        let result = try await execute(
            ["list"], within: listTimeout,
            timeoutError: .listFailed(reason: "超时"), launchError: { .listFailed(reason: $0) })
        guard result.exitCode == 0 else {
            throw ShortcutsError.listFailed(reason: result.stderr.isEmpty ? "exit \(result.exitCode)" : result.stderr)
        }
        return result.stdout
            .split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    public func run(name: String, input: String?) async throws -> String {
        let arguments: [String]
        if let input, !input.isEmpty {
            arguments = ["run", name, "-i", input]
        } else {
            arguments = ["run", name]
        }
        let result = try await execute(
            arguments, within: runTimeout,
            timeoutError: .timedOut(name: name), launchError: { .runFailed(name: name, reason: $0) })
        guard result.exitCode == 0 else {
            throw ShortcutsError.runFailed(
                name: name,
                reason: result.stderr.isEmpty ? "exit \(result.exitCode)" : result.stderr)
        }
        return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - 有界运行

    /// 启动并有界等待;超时 / 启动失败映射成本域错误,会话取消原样抛出。
    private func execute(
        _ arguments: [String],
        within timeout: Duration,
        timeoutError: ShortcutsError,
        launchError: (String) -> ShortcutsError
    ) async throws -> ProcessOutput {
        do {
            return try await launch(arguments).output(within: timeout)
        } catch ProcessRunError.timedOut {
            throw timeoutError
        } catch ProcessRunError.launchFailed(let reason) {
            throw launchError(reason)
        }
    }
}
