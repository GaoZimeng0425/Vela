import Foundation
import Testing
@testable import ShortcutsBridge

@Suite struct ShortcutsBridgeTests {
    /// 假执行器:按参数返回预设结果
    final class FakeExecutor: @unchecked Sendable {
        let handler: @Sendable ([String]) -> (Int32, String, String)
        private let lock = NSLock()
        private var callsStorage: [[String]] = []
        init(_ handler: @escaping @Sendable ([String]) -> (Int32, String, String)) {
            self.handler = handler
        }
        func record(_ args: [String]) { lock.lock(); defer { lock.unlock() }; callsStorage.append(args) }
        var calls: [[String]] { lock.lock(); defer { lock.unlock() }; return callsStorage }
    }

    private func makeRunner(fake: FakeExecutor) -> CLIShortcutsRunner {
        CLIShortcutsRunner(executor: { args in
            fake.record(args)
            return fake.handler(args)
        }, runTimeout: 2, listTimeout: 2)
    }

    @Test func listParsesNamesPerLine() async throws {
        let fake = FakeExecutor { _ in (0, "Open Spotify\n学习\n娱乐\n\n打开 Bilibili\n", "") }
        let names = try await makeRunner(fake: fake).listNames()
        #expect(names == ["Open Spotify", "学习", "娱乐", "打开 Bilibili"])
        #expect(fake.calls == [["list"]])
    }

    @Test func listFailureThrows() async {
        let fake = FakeExecutor { _ in (1, "", "no shortcuts database") }
        do {
            _ = try await makeRunner(fake: fake).listNames()
            Issue.record("expected listFailed")
        } catch let e as ShortcutsError {
            guard case .listFailed = e else { Issue.record("wrong error: \(e)"); return }
        } catch {
            Issue.record("unexpected error type: \(error)")
        }
    }

    @Test func runBuildsCommandWithInput() async throws {
        let fake = FakeExecutor { _ in (0, "done\n", "") }
        let out = try await makeRunner(fake: fake).run(name: "解除专注", input: nil)
        #expect(out == "done")
        #expect(fake.calls == [["run", "解除专注"]])

        _ = try await makeRunner(fake: fake).run(name: "学习", input: "swift")
        #expect(fake.calls.last == ["run", "学习", "-i", "swift"])
    }

    @Test func runFailureCarriesStderr() async {
        let fake = FakeExecutor { _ in (153, "", "Couldn't find shortcut") }
        do {
            _ = try await makeRunner(fake: fake).run(name: "不存在", input: nil)
            Issue.record("expected runFailed")
        } catch let e as ShortcutsError {
            guard case .runFailed(let name, let reason) = e else { Issue.record("wrong error"); return }
            #expect(name == "不存在")
            #expect(reason.contains("Couldn't find shortcut"))
        } catch {
            Issue.record("unexpected error type: \(error)")
        }
    }

    @Test func runTimesOut() async {
        // 执行器睡 3s,超时 0.2s → timedOut
        let fake = FakeExecutor { _ in
            Thread.sleep(forTimeInterval: 3)
            return (0, "", "")
        }
        let runner = CLIShortcutsRunner(executor: { args in try await fake.handler(args) },
                                        runTimeout: 0.2, listTimeout: 0.2)
        do {
            _ = try await runner.run(name: "慢", input: nil)
            Issue.record("expected timedOut")
        } catch let e as ShortcutsError {
            guard case .timedOut = e else { Issue.record("wrong error: \(e)"); return }
        } catch {
            Issue.record("unexpected error type: \(error)")
        }
    }
}
