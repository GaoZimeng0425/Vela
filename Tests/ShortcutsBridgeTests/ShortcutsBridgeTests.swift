import Foundation
import Testing
import ProcessRunner
@testable import ShortcutsBridge

/// 卡住的子进程被终止后也不退出,只有用例收尾 `finish()` 才放走:有界等待若去等它就永远返回不了,
/// 由套件时限判失败——「到点就返回」靠这个结构证明,不比墙钟
@Suite(.timeLimit(.minutes(1))) struct ShortcutsBridgeTests {
    /// 假子进程:给了输出就立即按预设退出;nil = 不退出且不理取消、终止,直到 `finish()`(只能靠有界等待脱身)。
    final class FakeProcess: RunningProcess, @unchecked Sendable {
        private let output: ProcessOutput?
        private let lock = NSLock()
        private var terminateCount = 0
        private var waiting = false
        private var finished = false
        private var exitWaiters: [CheckedContinuation<ProcessOutput, Never>] = []
        private var startWaiters: [CheckedContinuation<Void, Never>] = []
        private var terminateWaiters: [CheckedContinuation<Void, Never>] = []

        init(_ output: ProcessOutput?) { self.output = output }

        func waitForExit() async -> ProcessOutput {
            if let output { return output }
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

        func terminate() {
            let waiters = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
                terminateCount += 1
                defer { terminateWaiters.removeAll() }
                return terminateWaiters
            }
            waiters.forEach { $0.resume() }
        }

        /// 等到被终止过(已终止则立即返回)。有界等待先放调用方返回、再终止子进程(`FirstOutcome.settle` 先续体后终止),
        /// 调用方拿到超时 / 取消时终止可能还差一步,所以等终止信号再数次数
        func waitUntilTerminated() async {
            await withCheckedContinuation { continuation in
                let now = lock.withLock { () -> Bool in
                    if terminateCount > 0 { return true }
                    terminateWaiters.append(continuation)
                    return false
                }
                if now { continuation.resume() }
            }
        }
        var terminated: Int { lock.withLock { terminateCount } }

        /// 等到有界等待已经在等它退出(已在等则立即返回)
        func waitUntilWaiting() async {
            await withCheckedContinuation { continuation in
                let now = lock.withLock { () -> Bool in
                    if waiting { return true }
                    startWaiters.append(continuation)
                    return false
                }
                if now { continuation.resume() }
            }
        }

        /// 用例收尾:放还挂着的等待,不留悬着的任务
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

    /// 假启动器:记录每次的参数,按参数给出子进程
    final class FakeLauncher: @unchecked Sendable {
        private let make: @Sendable ([String]) -> FakeProcess
        private let lock = NSLock()
        private var callsStorage: [[String]] = []
        private var processesStorage: [FakeProcess] = []
        private var launchWaiters: [CheckedContinuation<FakeProcess, Never>] = []

        init(_ make: @escaping @Sendable ([String]) -> FakeProcess) { self.make = make }

        func launch(_ args: [String]) -> FakeProcess {
            let process = make(args)
            let waiters = lock.withLock { () -> [CheckedContinuation<FakeProcess, Never>] in
                callsStorage.append(args)
                processesStorage.append(process)
                defer { launchWaiters.removeAll() }
                return launchWaiters
            }
            waiters.forEach { $0.resume(returning: process) }
            return process
        }

        /// 等第一个子进程起来(已起则立即交回)
        func waitForLaunch() async -> FakeProcess {
            await withCheckedContinuation { continuation in
                let first = lock.withLock { () -> FakeProcess? in
                    if let first = processesStorage.first { return first }
                    launchWaiters.append(continuation)
                    return nil
                }
                if let first { continuation.resume(returning: first) }
            }
        }

        var calls: [[String]] { lock.withLock { callsStorage } }
        var processes: [FakeProcess] { lock.withLock { processesStorage } }
    }

    private func makeRunner(_ launcher: FakeLauncher, timeout: Duration = .seconds(2)) -> CLIShortcutsRunner {
        CLIShortcutsRunner(launch: { launcher.launch($0) }, runTimeout: timeout, listTimeout: timeout)
    }

    private func exits(_ code: Int32, _ stdout: String, _ stderr: String = "") -> FakeLauncher {
        FakeLauncher { _ in FakeProcess(ProcessOutput(exitCode: code, stdout: stdout, stderr: stderr)) }
    }

    @Test func listParsesNamesPerLine() async throws {
        let fake = exits(0, "Open Spotify\n学习\n娱乐\n\n打开 Bilibili\n")
        let names = try await makeRunner(fake).listNames()
        #expect(names == ["Open Spotify", "学习", "娱乐", "打开 Bilibili"])
        #expect(fake.calls == [["list"]])
    }

    @Test func listFailureThrows() async {
        let fake = exits(1, "", "no shortcuts database")
        do {
            _ = try await makeRunner(fake).listNames()
            Issue.record("expected listFailed")
        } catch let e as ShortcutsError {
            guard case .listFailed = e else { Issue.record("wrong error: \(e)"); return }
        } catch {
            Issue.record("unexpected error type: \(error)")
        }
    }

    @Test func runBuildsCommandWithInput() async throws {
        let fake = exits(0, "done\n")
        let out = try await makeRunner(fake).run(name: "解除专注", input: nil)
        #expect(out == "done")
        #expect(fake.calls == [["run", "解除专注"]])

        _ = try await makeRunner(fake).run(name: "学习", input: "swift")
        #expect(fake.calls.last == ["run", "学习", "-i", "swift"])
    }

    @Test func runFailureCarriesStderr() async {
        let fake = exits(153, "", "Couldn't find shortcut")
        do {
            _ = try await makeRunner(fake).run(name: "不存在", input: nil)
            Issue.record("expected runFailed")
        } catch let e as ShortcutsError {
            guard case .runFailed(let name, let reason) = e else { Issue.record("wrong error"); return }
            #expect(name == "不存在")
            #expect(reason.contains("Couldn't find shortcut"))
        } catch {
            Issue.record("unexpected error type: \(error)")
        }
    }

    @Test("卡住的快捷指令:到点返回「超时」,并终止子进程")
    func runTimesOutPromptlyAndTerminates() async {
        let fake = FakeLauncher { _ in FakeProcess(nil) }
        defer { fake.processes.forEach { $0.finish() } }
        await #expect(throws: ShortcutsError.timedOut(name: "慢")) {
            try await makeRunner(fake, timeout: .milliseconds(200)).run(name: "慢", input: nil)
        }
        for process in fake.processes { await process.waitUntilTerminated() }
        for process in fake.processes { await process.waitUntilTerminated() }
        #expect(fake.processes.map(\.terminated) == [1])
    }

    @Test("列表卡住:到点返回列表失败,并终止子进程")
    func listTimesOut() async {
        let fake = FakeLauncher { _ in FakeProcess(nil) }
        defer { fake.processes.forEach { $0.finish() } }
        await #expect(throws: ShortcutsError.listFailed(reason: "超时")) {
            try await makeRunner(fake, timeout: .milliseconds(100)).listNames()
        }
        for process in fake.processes { await process.waitUntilTerminated() }
        for process in fake.processes { await process.waitUntilTerminated() }
        #expect(fake.processes.map(\.terminated) == [1])
    }

    @Test("会话被打断:正在跑的快捷指令立即结束,子进程被终止")
    func interruptionTerminates() async {
        let fake = FakeLauncher { _ in FakeProcess(nil) }
        defer { fake.processes.forEach { $0.finish() } }
        let runner = makeRunner(fake, timeout: .seconds(30))
        let running = Task { try await runner.run(name: "长", input: nil) }
        await fake.waitForLaunch().waitUntilWaiting()  // 子进程起来了、有界等待已经在等它退出,再打断
        running.cancel()
        await #expect(throws: CancellationError.self) { try await running.value }
        for process in fake.processes { await process.waitUntilTerminated() }
        for process in fake.processes { await process.waitUntilTerminated() }
        #expect(fake.processes.map(\.terminated) == [1])
    }
}
