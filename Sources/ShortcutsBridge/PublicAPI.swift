import Foundation

/// ShortcutsBridge — macOS 快捷指令桥(/usr/bin/shortcuts CLI 封装)。
/// 让"运行系统快捷指令"成为菜单/语音可触发的动作(M2 接入 AgentTool 目录后
/// 即为 `run_shortcut` 工具的实现底座)。
public enum ShortcutsError: Error, Sendable, CustomStringConvertible {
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

/// 执行器抽象:真实现 spawn /usr/bin/shortcuts;测试注入假实现。
public typealias CLIExecuting = @Sendable ([String]) async throws -> (exitCode: Int32, stdout: String, stderr: String)

/// 真实执行器:Process + 管道读输出。
public struct RealCLIExecutor: Sendable {
    public init() {}

    public func callAsFunction(_ arguments: [String]) async throws -> (exitCode: Int32, stdout: String, stderr: String) {
        try await withCheckedThrowingContinuation { continuation in
            Task.detached(priority: .utility) {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/shortcuts")
                process.arguments = arguments
                let outPipe = Pipe(), errPipe = Pipe()
                process.standardOutput = outPipe
                process.standardError = errPipe
                do {
                    try process.run()
                } catch {
                    continuation.resume(throwing: ShortcutsError.listFailed(reason: "\(error)"))
                    return
                }
                let out = outPipe.fileHandleForReading.readDataToEndOfFile()
                let err = errPipe.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                continuation.resume(returning: (
                    process.terminationStatus,
                    String(data: out, encoding: .utf8) ?? "",
                    String(data: err, encoding: .utf8) ?? ""
                ))
            }
        }
    }
}

/// CLI 封装:list / run -i input,带超时(run 默认 30s,list 10s)。
public final class CLIShortcutsRunner: ShortcutsRunning, @unchecked Sendable {
    private let execute: CLIExecuting
    private let runTimeout: TimeInterval
    private let listTimeout: TimeInterval

    public init(
        executor: @escaping CLIExecuting = { args in try await RealCLIExecutor()(args) },
        runTimeout: TimeInterval = 30,
        listTimeout: TimeInterval = 10
    ) {
        self.execute = executor
        self.runTimeout = runTimeout
        self.listTimeout = listTimeout
    }

    public func listNames() async throws -> [String] {
        let result = try await withTimeout(listTimeout, onTimeout: {
            throw ShortcutsError.listFailed(reason: "超时")
        }) {
            try await self.execute(["list"])
        }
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
        let result = try await withTimeout(runTimeout, onTimeout: {
            throw ShortcutsError.timedOut(name: name)
        }) {
            try await self.execute(arguments)
        }
        guard result.exitCode == 0 else {
            throw ShortcutsError.runFailed(
                name: name,
                reason: result.stderr.isEmpty ? "exit \(result.exitCode)" : result.stderr)
        }
        return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - 超时竞赛

    private func withTimeout<T: Sendable>(
        _ seconds: TimeInterval,
        onTimeout: @escaping @Sendable () throws -> T,
        _ body: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await body() }
            group.addTask {
                try? await Task.sleep(for: .seconds(seconds))
                return try onTimeout()
            }
            guard let first = try await group.next() else {
                return try onTimeout()
            }
            group.cancelAll()
            return first
        }
    }
}
