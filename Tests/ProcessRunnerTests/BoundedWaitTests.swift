import Foundation
import Testing
@testable import ProcessRunner

/// 有界等待(工单 20):超时 / 调用方取消 → 立即返回并终止子进程,不等它真的退出。
struct BoundedWaitTests {
    /// 假子进程:`exitAfter` 后退出;被终止后还要再拖 `lingerAfterTerminate` 才退出(模拟不理 SIGTERM)。
    /// 等待本身不响应取消——证明返回靠的是有界等待,不是子进程配合。
    final class FakeProcess: RunningProcess, @unchecked Sendable {
        private let lock = NSLock()
        private let exitAfter: Duration?
        private let lingerAfterTerminate: Duration
        private var terminatedAt: ContinuousClock.Instant?
        private(set) var terminateCount = 0

        init(exitAfter: Duration?, lingerAfterTerminate: Duration = .seconds(5)) {
            self.exitAfter = exitAfter
            self.lingerAfterTerminate = lingerAfterTerminate
        }

        func waitForExit() async -> ProcessOutput {
            let start = ContinuousClock.now
            while true {
                let now = ContinuousClock.now
                if let exitAfter, now - start >= exitAfter { return ProcessOutput(exitCode: 0, stdout: "done", stderr: "") }
                if let at = lock.withLock({ terminatedAt }), now - at >= lingerAfterTerminate {
                    return ProcessOutput(exitCode: 15, stdout: "", stderr: "")
                }
                try? await Task.sleep(for: .milliseconds(10))
            }
        }

        func terminate() {
            lock.withLock {
                terminateCount += 1
                if terminatedAt == nil { terminatedAt = .now }
            }
        }

        var terminated: Int { lock.withLock { terminateCount } }
    }

    @Test("正常退出:拿到输出,不终止")
    func normalExit() async throws {
        let process = FakeProcess(exitAfter: .milliseconds(20))
        let output = try await process.output(within: .seconds(2))
        #expect(output == ProcessOutput(exitCode: 0, stdout: "done", stderr: ""))
        #expect(process.terminated == 0)
    }

    @Test("永不退出:到点立即抛超时并终止,不等它退出")
    func timeoutTerminatesAndReturnsPromptly() async {
        let process = FakeProcess(exitAfter: nil)
        let start = ContinuousClock.now
        await #expect(throws: ProcessRunError.timedOut) {
            try await process.output(within: .milliseconds(100))
        }
        #expect(ContinuousClock.now - start < .seconds(1))
        #expect(process.terminated == 1)
    }

    @Test("调用方取消(会话被打断):立即抛取消并终止,不等它退出")
    func cancellationTerminatesAndReturnsPromptly() async {
        let process = FakeProcess(exitAfter: nil)
        let waiting = Task { try await process.output(within: .seconds(30)) }
        try? await Task.sleep(for: .milliseconds(50))
        let start = ContinuousClock.now
        waiting.cancel()
        let result = await waiting.result
        #expect(ContinuousClock.now - start < .seconds(1))
        #expect(throws: CancellationError.self) { try result.get() }
        #expect(process.terminated == 1)
    }

    @Test("已取消的任务里调用:不启动等待,直接终止并抛取消")
    func alreadyCancelled() async {
        let process = FakeProcess(exitAfter: nil)
        let waiting = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await process.output(within: .seconds(30))
        }
        await #expect(throws: CancellationError.self) { try await waiting.value }
        #expect(process.terminated == 1)
    }
}
