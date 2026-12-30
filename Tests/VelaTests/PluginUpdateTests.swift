import Foundation
import ProcessRunner
import Testing
import TestTempRoot
import TestWaits
@testable import Plugins
@testable import Vela

/// 本机的假仓库,当作 GitHub 上的 o/r。里面一个插件 `a`;git 的配置一律不读
private struct Remote {
    let url = TestTempRoot.url.appendingPathComponent("plugin-remote-\(UUID().uuidString.prefix(8))", isDirectory: true)

    init() async throws {
        try FileManager.default.createDirectory(at: url.appendingPathComponent(".claude-plugin"),
                                                withIntermediateDirectories: true)
        try await git("init", "--quiet", "--initial-branch=main")
        try await git("config", "uploadpack.allowReachableSHA1InWant", "true")
    }

    func commit(command: String = "/bin/cat", note: String) async throws {
        let manifest = #"{"name":"a","services":{"s":{"command":"\#(command)"}}}"#
        try Data(manifest.utf8).write(to: url.appendingPathComponent(".claude-plugin/plugin.json"))
        try Data(note.utf8).write(to: url.appendingPathComponent("note"))
        try await git("add", "--all")
        try await git("commit", "--quiet", "-m", "c")
    }

    private func git(_ arguments: String...) async throws {
        let environment = ["-i", "PATH=/usr/bin:/bin", "HOME=\(url.path)", "GIT_CONFIG_NOSYSTEM=1",
                           "GIT_CONFIG_GLOBAL=/dev/null", "GIT_AUTHOR_NAME=t", "GIT_AUTHOR_EMAIL=t@example.invalid",
                           "GIT_COMMITTER_NAME=t", "GIT_COMMITTER_EMAIL=t@example.invalid", "/usr/bin/git", "-C", url.path]
        let process = try SystemProcess(executable: "/usr/bin/env", arguments: environment + arguments, mergeOutput: true)
        let output = try await process.output(within: .seconds(60))
        #expect(output.exitCode == 0, "\(output.stdout)")
    }

    var fetcher: PluginFetcher {
        var fetcher = PluginFetcher()
        let address = url.absoluteString
        fetcher.git.protocolName = "file"
        fetcher.git.remote = { _ in address }
        return fetcher
    }
}

@Suite("从 GitHub 来的插件更新;换代码那会儿不许再起", .serialized, .timeLimit(.minutes(5)))
struct PluginUpdateTests {
    private let id = PluginRepositoryID.github("o/r")

    /// 加好、打开、在跑
    private func opened() async throws -> (Remote, PluginFixture) {
        let remote = try await Remote()
        try await remote.commit(note: "1")
        let fixture = try await PluginFixture(fetcher: remote.fetcher)
        _ = try await fixture.mounting.add("o/r").get()
        let fingerprint = await fixture.mounting.overview().first?.plugins.first?.fingerprint
        try await fixture.mounting.save(PluginEdit(values: [:], agents: [], approves: fingerprint), plugin: "a").get()
        return (remote, fixture)
    }

    private func plugin(_ fixture: PluginFixture) async throws -> PluginInfo {
        try #require(await fixture.mounting.overview().first?.plugins.first)
    }

    @Test("提交号变了、命令没变:换一个进程接着开")
    func sameCommand() async throws {
        let (remote, fixture) = try await opened()
        let before = try #require(fixture.running().first?.pid)
        try await remote.commit(note: "2")
        let change = try await fixture.mounting.update(id).get()
        #expect(change.paused.isEmpty && !change.alreadyLatest)
        #expect(fixture.running().count == 1 && fixture.running().first?.pid != before)
        #expect(try await plugin(fixture).enabled)
        #expect(try await fixture.mounting.update(id).get().alreadyLatest)
        await fixture.finish()
    }

    @Test("命令变了:关上、停掉、提示一次")
    func changedCommand() async throws {
        let (remote, fixture) = try await opened()
        try await remote.commit(command: "/usr/bin/tee", note: "2")
        #expect(try await fixture.mounting.update(id).get().paused == ["a"])
        _ = await fixture.mounting.reload()
        let info = try await plugin(fixture)
        #expect(!info.enabled && info.review == .commandsChanged && fixture.running().isEmpty)
        #expect(fixture.notices.all.filter { $0.contains("要跑的命令变了,先关上了") }.count == 1)
        await fixture.finish()
    }

    @Test("换代码中途失败:停掉的照原样拉回来")
    func failedHalfway() async throws {
        let (remote, fixture) = try await opened()
        let before = try #require(fixture.running().first?.pid)
        try await remote.commit(note: "2")
        let folder = fixture.root.appendingPathComponent("a").path
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: folder)
        let result = await fixture.mounting.update(id)
        try FileManager.default.setAttributes([.immutable: false], ofItemAtPath: folder)
        #expect(!result.map { _ in () }.problem.isEmpty)
        #expect(fixture.running().count == 1 && fixture.running().first?.pid != before)
        #expect(try await plugin(fixture).enabled)
        await fixture.finish()
    }

    @Test("拉取不占队:期间关得掉、移得掉,第二次更新说正在更新;落地时发现仓库没了就说")
    func removedWhileFetching() async throws {
        let remote = try await Remote()
        try await remote.commit(note: "1")
        // 替身 git:flag 在就先等着(最多 150 秒)
        let (git, flag) = (remote.url.appendingPathComponent("slow-git"), remote.url.appendingPathComponent("flag"))
        let script = """
        #!/bin/sh
        i=0; while [ -f "\(flag.path)" ] && [ $i -lt 3000 ]; do sleep 0.05; i=$((i+1)); done
        exec /usr/bin/git "$@"
        """
        try Data(script.utf8).write(to: git)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: git.path)
        var fetcher = remote.fetcher
        fetcher.git.executable = git.path
        let fixture = try await PluginFixture(fetcher: fetcher)
        _ = try await fixture.mounting.add("o/r").get()
        let fingerprint = await fixture.mounting.overview().first?.plugins.first?.fingerprint
        try await fixture.mounting.save(PluginEdit(values: [:], agents: [], approves: fingerprint), plugin: "a").get()
        try await remote.commit(note: "2")
        try Data().write(to: flag)
        let finished = PluginCollected<String>()
        let (mounting, id) = (fixture.mounting, id)
        let update = Task {
            let result = await mounting.update(id)
            finished.add("done")
            return result
        }
        // 等它真的开始拉:临时目录出现了
        #expect(await TestWaits.until {
            (try? FileManager.default.contentsOfDirectory(atPath: fixture.root.path))?
                .contains { $0.hasPrefix(".staging-") } == true
        })
        #expect(await mounting.update(id).map { _ in () }.problem.contains("正在添加或更新"))
        try await mounting.setEnabled(false, plugin: "a").get()
        #expect(fixture.running().isEmpty)
        try await mounting.remove(id).get()
        #expect(finished.all.isEmpty)
        try FileManager.default.removeItem(at: flag)
        #expect(await update.value.map { _ in () }.problem == "更新时它被移除了。")
        #expect(await mounting.overview().isEmpty)
        await fixture.finish()
    }

    @Test("停稳之后,排着的自动重启不再起它")
    func noAutomaticRestartAfterHalt() async throws {
        let clock = StepClock()
        let fixture = try await PluginFixture(clock: clock)
        try fixture.install(script: #"echo x >> "$CLAUDE_PLUGIN_DATA/runs"; exit 1"#)
        _ = await fixture.mounting.reload()
        func runs() -> Int { fixture.output("runs")?.split(separator: "\n").count ?? 0 }
        func retrying() async -> Bool {
            if case .failed(let failure)? = await fixture.mounting.state(of: "folder-watch") { failure.retryAt != nil } else { false }
        }
        var waiting = await retrying()
        for _ in 0..<3000 where !waiting {
            try await Task.sleep(for: .milliseconds(20))
            waiting = await retrying()
        }
        #expect(waiting && runs() == 1)
        await fixture.mounting.halt(["folder-watch"])
        clock.advance(600)
        try await Task.sleep(for: .milliseconds(500))
        #expect(runs() == 1 && fixture.running().isEmpty)
        await fixture.finish()
    }
}
