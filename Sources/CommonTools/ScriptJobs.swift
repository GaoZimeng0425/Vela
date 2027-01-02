import AgentCore
import Foundation
import ProcessRunner

/// `BackgroundScripting` 的真实现:后台命令在 `runner` 上跑,活多久看这次运行——没有超时,
/// `stop(_:)` 停某一条,`terminateAll()`(运行结束时调)终止还在跑的。一条命令一个任务,任务号在这次运行里递增(job-1、job-2…)。
public actor ScriptJobs: BackgroundScripting {
    /// 后台命令交给 runner 的超时:等于「不限」——它活到这次运行结束
    public static let lifetime: Duration = .seconds(24 * 60 * 60)

    /// 命令自己怎么收的场。取消只说「被取消了」,是谁取消的看 `stoppedAfter`
    private enum Ending: Sendable {
        case finished(exitCode: Int32, output: String)
        case failed(String)
        case cancelled
    }

    private struct Job {
        let startedAt: ContinuousClock.Instant
        /// 结果一出来就定下;等它用 `value(within:)`,等到上限不取消它
        let ending: Task<Ending, Never>
    }

    private static let endedWithRun = "已被终止:这次任务结束时它还没跑完"

    private let runner: any ScriptRunning
    private var jobs: [String: Job] = [:]
    /// 被 `stop(_:)` 取消的那些:取消时已经跑了多久。单独一张表,等到结果之后现查,等的期间刚停掉的也查得到
    private var stoppedAfter: [String: Duration] = [:]
    private var next = 1

    public init(runner: any ScriptRunning) {
        self.runner = runner
    }

    public func start(_ command: String, writeFolders: [String]) async -> String {
        let id = "job-\(next)"
        next += 1
        let runner = runner
        // detached 不带任务局部值,只读规划档要自己递进去
        let readOnly = ReadOnlyRun.isOn
        // detached:命令属于这次运行,不属于调它的那一方——那次调用返回、被取消,都不影响它;
        // 只有 stop(_:) 与 terminateAll() 取消这个任务(取消传进 runner → 终止整个进程组)
        jobs[id] = Job(startedAt: .now, ending: Task.detached(priority: .utility) {
            do {
                let result = try await ReadOnlyRun.$isOn.withValue(readOnly) {
                    try await runner.run(command: command, writeFolders: writeFolders, timeout: ScriptJobs.lifetime)
                }
                return .finished(exitCode: result.exitCode, output: result.output)
            } catch is CancellationError {
                return .cancelled
            } catch ProcessRunError.launchFailed(let reason) {
                return .failed("启动 shell 失败:\(reason)")
            } catch {
                return .failed("执行失败:\(error.localizedDescription)")
            }
        })
        return id
    }

    public func wait(_ job: String, for timeout: Duration) async -> BackgroundScriptOutcome {
        guard let entry = jobs[job] else { return .unknown }
        switch await entry.ending.value(within: timeout) {
        case nil: return .stillRunning(elapsed: entry.startedAt.duration(to: .now))
        case .finished(let exitCode, let output): return .finished(exitCode: exitCode, output: output)
        case .failed(let reason): return .failed(reason)
        case .cancelled: return stoppedAfter[job].map { .stopped(after: $0) } ?? .failed(Self.endedWithRun)
        }
    }

    public func stop(_ job: String) async -> BackgroundScriptStop {
        guard let entry = jobs[job] else { return .unknown }
        // 谁先取消的算谁的:停过的、运行结束时终止的,这里不再记
        let first = !entry.ending.isCancelled
        if first {
            stoppedAfter[job] = entry.startedAt.duration(to: .now)
            entry.ending.cancel()
        }
        // 已经跑完的取消是空操作;同时跑完的,先定下的那个结果算数
        switch await entry.ending.value {
        case .finished(let exitCode, let output): return .finished(exitCode: exitCode, output: output)
        case .failed(let reason): return .failed(reason)
        case .cancelled:
            guard let after = stoppedAfter[job] else { return .failed(Self.endedWithRun) }
            return first ? .stopped(after: after) : .alreadyStopped(after: after)
        }
    }

    public func terminateAll() async {
        // 已结束的任务取消是空操作:一条条取消过去即可,不必先分清谁还在跑
        for job in jobs.values { job.ending.cancel() }
    }
}
