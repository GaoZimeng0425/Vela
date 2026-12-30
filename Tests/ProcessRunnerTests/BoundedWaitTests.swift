import Foundation
import Testing
import TestWaits
@testable import ProcessRunner

/// 有界等待(工单 20):超时 / 调用方取消 → 立即返回并终止子进程,不等它真的退出。
/// 「不等它退出」靠结构证明:假子进程被终止后也不退出(不理 SIGTERM),只有用例收尾 `finish()` 才放它走——
/// 有界等待若去等子进程,就永远返回不了,由套件时限判失败。不比墙钟。
/// 返回即已终止:`FirstOutcome.settle` 先发终止再放调用方返回,所以拿到超时 / 取消后直接数终止次数
@Suite(.timeLimit(.minutes(5)))
struct BoundedWaitTests {
    /// 假子进程:`exitsAtOnce` 立即退出;否则一直不退出,终止也不理,直到 `finish()`。等待本身不响应取消
    final class FakeProcess: RunningProcess, @unchecked Sendable {
        private let lock = NSLock()
        private let exitsAtOnce: Bool
        private var terminateCount = 0
        private var waiting = false
        private var finished = false
        private var exitWaiters: [CheckedContinuation<ProcessOutput, Never>] = []
        private var startWaiters: [CheckedContinuation<Void, Never>] = []

        init(exitsAtOnce: Bool) { self.exitsAtOnce = exitsAtOnce }

        func waitForExit() async -> ProcessOutput {
            if exitsAtOnce { return ProcessOutput(exitCode: 0, stdout: "done", stderr: "") }
            return await withCheckedContinuation { continuation in
                let (started, done) = lock.withLock { () -> ([CheckedContinuation<Void, Never>], Bool) in
                    waiting = true
                    if !finished { exitWaiters.append(continuation) }
                    defer { startWaiters.removeAll() }
                    return (startWaiters, finished)
                }
                started.forEach { $0.resume() }
                if done { continuation.resume(returning: Self.killed) }
            }
        }

        func terminate() { lock.withLock { terminateCount += 1 } }

        var terminated: Int { lock.withLock { terminateCount } }

        /// 等到有界等待已经在等子进程退出(已在等则立即返回)。最多等一小会儿:实现退化时等不到,当场报红而不是挂死
        func waitUntilWaiting(sourceLocation: SourceLocation = #_sourceLocation) async {
            _ = await TestWaits.bounded(sourceLocation: sourceLocation) { await self.waitUntilWaitingUnbounded() }
        }

        private func waitUntilWaitingUnbounded() async {
            await withCheckedContinuation { continuation in
                let now = lock.withLock { () -> Bool in
                    if waiting { return true }
                    startWaiters.append(continuation)
                    return false
                }
                if now { continuation.resume() }
            }
        }

        /// 用例收尾:放还挂着的等待退出,不留悬着的任务
        func finish() {
            let waiters = lock.withLock { () -> [CheckedContinuation<ProcessOutput, Never>] in
                finished = true
                defer { exitWaiters.removeAll() }
                return exitWaiters
            }
            waiters.forEach { $0.resume(returning: Self.killed) }
        }

        private static let killed = ProcessOutput(exitCode: 15, stdout: "", stderr: "")
    }

    @Test("正常退出:拿到输出,不终止")
    func normalExit() async throws {
        let process = FakeProcess(exitsAtOnce: true)
        let output = try await process.output(within: .seconds(60))
        #expect(output == ProcessOutput(exitCode: 0, stdout: "done", stderr: ""))
        #expect(process.terminated == 0)
    }

    @Test("永不退出:到点抛超时并终止,不等它退出")
    func timeoutTerminatesAndReturnsPromptly() async {
        let process = FakeProcess(exitsAtOnce: false)
        defer { process.finish() }
        await #expect(throws: ProcessRunError.timedOut) {
            try await process.output(within: .milliseconds(100))
        }
        #expect(process.terminated == 1)
    }

    @Test("调用方取消(会话被打断):抛取消并终止,不等它退出")
    func cancellationTerminatesAndReturnsPromptly() async {
        let process = FakeProcess(exitsAtOnce: false)
        defer { process.finish() }
        let waiting = Task { try await process.output(within: .seconds(60)) }
        await process.waitUntilWaiting() // 已经在等子进程退出,再取消
        waiting.cancel()
        await #expect(throws: CancellationError.self) { try await TestWaits.result(waiting) }
        #expect(process.terminated == 1)
    }

    @Test("已取消的任务里调用:不启动等待,直接终止并抛取消")
    func alreadyCancelled() async {
        let process = FakeProcess(exitsAtOnce: false)
        defer { process.finish() }
        let waiting = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await process.output(within: .seconds(60))
        }
        await #expect(throws: CancellationError.self) { try await TestWaits.result(waiting) }
        #expect(process.terminated == 1)
    }
}
