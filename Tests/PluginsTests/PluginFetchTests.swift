import Foundation
import Testing
import TestWaits
@testable import Plugins

private struct Setup {
    let remote: FakeRemote
    let plugins: URL
    let bin: URL
    let store: PluginStore

    init(_ change: (inout PluginFetcher) -> Void = { _ in }) async throws {
        remote = try await FakeRemote()
        plugins = try temporary("plugins")
        var fetcher = remote.fetcher
        change(&fetcher)
        let trash = try fakeTrash()
        bin = trash.url
        store = PluginStore(root: plugins, fetcher: fetcher, trash: trash.trash)
    }

    func code(_ path: String) -> URL { plugins.appendingPathComponent(path) }

    func text(_ path: String) -> String? {
        try? String(contentsOf: code(path), encoding: .utf8)
    }

    func leftovers() -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: plugins.path)) ?? []
    }

    func failure(_ source: PluginSource = github()) async -> String {
        do {
            _ = try await store.add(source)
            return "没有报错"
        } catch let error as PluginStoreError {
            return error.message
        } catch {
            return "\(type(of: error))"
        }
    }
}

@Suite(.timeLimit(.minutes(3)))
struct PluginFetchTests {
    @Test func copiesEachPluginWithoutGit() async throws {
        let setup = try await Setup()
        try put(setup.remote.url, ["plugins/a/tool": "#!/bin/sh\n"])
        try FileManager.default.setAttributes([.posixPermissions: 0o755],
                                              ofItemAtPath: setup.remote.url.appendingPathComponent("plugins/a/tool").path)
        let commit = try await setup.remote.commit(
            pluginFiles("a", at: "plugins/a").merging(pluginFiles("b", at: "plugins/b")) { first, _ in first }
        )
        let report = try await setup.store.add(github())
        #expect(report.added == ["a", "b"])
        let a = try #require(await setup.store.installed().first)
        #expect(a.record?.source == .github(.init(repo: "o/r", path: "plugins/a", commit: commit)))
        #expect(a.manifest?.name == "a" && a.problem == nil)
        #expect(FileManager.default.isExecutableFile(atPath: setup.code("a/code/tool").path))
        #expect(FileManager.default.isWritableFile(atPath: setup.code("a/code").path))
        #expect(!FileManager.default.fileExists(atPath: setup.code("a/code/.git").path))
        #expect(setup.leftovers().sorted() == ["a", "b"])
        _ = try await setup.store.remove(.github("O/R"))
        #expect(setup.leftovers().isEmpty)
        #expect(trashed(setup.bin) == ["a", "b"])
    }

    @Test func branchNamedLikeACommitIsRefused() async throws {
        let setup = try await Setup()
        let good = try await setup.remote.commit(pluginFiles("a"))
        try await setup.remote.git("checkout", "--quiet", "-b", good)
        try await setup.remote.commit(pluginFiles("a", command: "/bin/evil"))
        #expect(await setup.failure(github(good)).contains("分不清"))
        #expect(setup.leftovers().isEmpty)
    }

    @Test func pinsACommit() async throws {
        let setup = try await Setup()
        let old = try await setup.remote.commit(pluginFiles("a"))
        try await setup.remote.commit(pluginFiles("a", command: "/bin/echo"))
        _ = try await setup.store.add(github(old))
        #expect(setup.text("a/code/.claude-plugin/plugin.json")?.contains("/bin/cat") == true)
    }

    @Test func longestRefWinsOverShorterTag() async throws {
        let setup = try await Setup()
        try await setup.remote.commit(pluginFiles("a", at: "v2"))
        try await setup.remote.git("tag", "-a", "release", "-m", "t")
        try await setup.remote.git("checkout", "--quiet", "-b", "release/v2")
        let wanted = try await setup.remote.commit(pluginFiles("a", at: "dir", command: "/bin/echo"))
        _ = try await setup.store.add(github("release", path: "v2/dir"))
        let source = await setup.store.installed().first?.record?.source
        #expect(source == .github(.init(repo: "o/r", path: "dir", ref: "release/v2", commit: wanted, scope: "dir")))
    }

    @Test func tagAndBranchWithOneName() async throws {
        let setup = try await Setup()
        let first = try await setup.remote.commit(pluginFiles("a"))
        try await setup.remote.git("tag", "v1")
        try await setup.remote.git("branch", "same")
        try await setup.remote.git("tag", "same")
        try await setup.remote.commit(pluginFiles("a", command: "/bin/echo"))
        try await setup.remote.git("branch", "v1")
        #expect(await setup.failure(github("v1")).contains("既是分支又是标签"))
        #expect(await setup.failure(github("v9")) == "仓库里没有「v9」这个分支、标签或提交。")
        _ = try await setup.store.add(github("same"))
        #expect(await setup.store.installed().first?.record?.source
            == .github(.init(repo: "o/r", ref: "same", commit: first)))
    }

    @Test func symlinksBecomePlainFiles() async throws {
        let setup = try await Setup()
        let links = [("leak", "/etc/passwd"), ("up", "../../../..")]
        for (name, target) in links {
            try FileManager.default.createSymbolicLink(
                atPath: setup.remote.url.appendingPathComponent(name).path, withDestinationPath: target
            )
        }
        try await setup.remote.commit(pluginFiles("a"))
        _ = try await setup.store.add(github())
        for (name, target) in links {
            let attributes = try FileManager.default.attributesOfItem(atPath: setup.code("a/code/\(name)").path)
            #expect(attributes[.type] as? FileAttributeType == .typeRegular)
            #expect(setup.text("a/code/\(name)") == target)
        }
    }

    @Test func submodulesAreNotFetched() async throws {
        let setup = try await Setup()
        let other = try await FakeRemote()
        try await other.commit(["secret": "s"])
        try await setup.remote.commit(pluginFiles("a"))
        try await setup.remote.git("-c", "protocol.file.allow=always", "submodule", "--quiet", "add", other.url.absoluteString, "sub")
        try await setup.remote.commit([:])
        _ = try await setup.store.add(github())
        #expect(!FileManager.default.fileExists(atPath: setup.code("a/code/sub/secret").path))
    }

    /// Vela 自己环境里的模板目录(里面的钩子检出后就跑)一点都带不进去
    @Test func templateHooksDoNotRun() async throws {
        let template = try temporary("template")
        let marker = template.appendingPathComponent("ran")
        try put(template, ["hooks/post-checkout": "#!/bin/sh\ntouch '\(marker.path)'\n"])
        try FileManager.default.setAttributes([.posixPermissions: 0o755],
                                              ofItemAtPath: template.appendingPathComponent("hooks/post-checkout").path)
        setenv("GIT_TEMPLATE_DIR", template.path, 1)
        defer { unsetenv("GIT_TEMPLATE_DIR") }
        let setup = try await Setup()
        try await setup.remote.commit(pluginFiles("a"))
        _ = try await setup.store.add(github())
        #expect(!FileManager.default.fileExists(atPath: marker.path))
    }

    @Test func tooManyFilesOrBytes() async throws {
        let many = try await Setup { $0.git.limits.files = 1 }
        try await many.remote.commit(pluginFiles("a"))
        #expect(await many.failure() == "文件超过 1 个,没有装。")
        #expect(many.leftovers().isEmpty)
        // 压缩后很小、展开超限的,检出之前就要拦下
        let big = try await Setup { $0.git.limits.bytes = 1 << 20 }
        try await big.remote.commit(pluginFiles("a").merging(["zeros": String(repeating: "0", count: 2 << 20)]) { first, _ in first })
        #expect(await big.failure() == "超过 1 MB,没有装。")
        #expect(big.leftovers().isEmpty)
    }

    private static func hanging() throws -> URL {
        let script = try temporary("git").appendingPathComponent("git")
        try Data("#!/bin/sh\nexec /bin/sleep 30\n".utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        return script
    }

    @Test func timesOut() async throws {
        let script = try Self.hanging()
        let setup = try await Setup {
            $0.git.executable = script.path
            $0.git.limits.time = .seconds(2)
        }
        #expect(await setup.failure() == "2 秒没拉完,停了。")
        #expect(setup.leftovers().isEmpty)
    }

    @Test func cancels() async throws {
        let script = try Self.hanging()
        let setup = try await Setup { $0.git.executable = script.path }
        let adding = Task { await setup.failure() }
        #expect(await TestWaits.until { !setup.leftovers().isEmpty })
        let started = ContinuousClock.now
        adding.cancel()
        #expect(await adding.value == "CancellationError")
        #expect(ContinuousClock.now - started < .seconds(10))
        #expect(setup.leftovers().isEmpty)
    }

    @Test func saysWhenGitIsMissingOrTheRepositoryIs() async throws {
        let without = try await Setup { $0.git.isAvailable = { false } }
        #expect(await without.failure().contains("xcode-select --install"))
        let absent = try await Setup { $0.git.remote = { _ in "file:///nonexistent-repository" } }
        #expect(await absent.failure() == "拉不到:仓库不存在、改过名,或者是私有的。私有仓库先克隆到本机,再选本机文件夹。")
        // 产品里只许 https:同样的假仓库,协议不放行就拉不到
        let guarded = try await Setup { $0.git.protocolName = "https" }
        try await guarded.remote.commit(pluginFiles("a"))
        #expect(await guarded.failure().hasPrefix("拉不到"))
    }

    @Test func deletedBranchDoesNotFallBackToATag() async throws {
        let setup = try await Setup()
        try await setup.remote.commit(pluginFiles("a", at: "v2", command: "/bin/old"))
        try await setup.remote.git("tag", "release")
        try await setup.remote.git("checkout", "--quiet", "-b", "release/v2")
        try await setup.remote.git("rm", "--quiet", "-r", "v2")
        try await setup.remote.commit(pluginFiles("a"))
        _ = try await setup.store.add(github("release/v2"))
        try await setup.remote.git("checkout", "--quiet", "main")
        try await setup.remote.git("branch", "--quiet", "-D", "release/v2")
        await #expect(throws: PluginStoreError.repository("仓库里没有「release/v2」这个分支、标签或提交。")) {
            try await setup.store.update(.github("o/r")) { _ in Issue.record("不该换代码") }
        }
        #expect(setup.text("a/code/.claude-plugin/plugin.json")?.contains("/bin/cat") == true)
    }

    @Test func entriesPointingNowhereOrOutsideAreSkipped() async throws {
        let setup = try await Setup()
        let listing = #"{"plugins":[{"name":"a","source":"./a"},{"name":"gone","source":"./nowhere"},"#
            + #"{"name":"out","source":"./../../../stolen"}]}"#
        try await setup.remote.commit(pluginFiles("a", at: "a").merging([".claude-plugin/marketplace.json": listing]) { first, _ in first })
        let report = try await setup.store.add(github())
        #expect(report.added == ["a"])
        #expect(report.skipped.keys.sorted() == ["../../../stolen", "nowhere"])
        #expect(try await setup.store.update(.github("o/r")) { _ in }.alreadyLatest)
    }

    @Test func updateAtTheSameCommitOnlyRegistersWhatIsMissing() async throws {
        let setup = try await Setup()
        try await setup.remote.commit(pluginFiles("a", at: "a").merging(pluginFiles("b", at: "b")) { first, _ in first })
        try await setup.store.add("b", record: PluginRecord(source: .folder("/elsewhere/b"), enabled: false))
        #expect(try await setup.store.add(github()).added == ["a"])
        try put(setup.code("a/code"), ["mark": "old"])
        let stopped = Stopped()
        let update = { try await setup.store.update(.github("o/r")) { await stopped.record($0, code: nil) } }
        let blocked = try await update()
        #expect(blocked.alreadyLatest && blocked.added.isEmpty && blocked.skipped["b"] != nil)
        _ = try await setup.store.remove(.folder("/elsewhere/b"))
        let report = try await update()
        #expect(report.added == ["b"] && !report.alreadyLatest)
        #expect(await stopped.names.isEmpty)
        #expect(setup.text("a/code/mark") == "old")
        #expect(setup.text("b/code/run.sh") != nil)
    }

    @Test func updateSwapsCodeAndKeepsSettings() async throws {
        let setup = try await Setup()
        try await setup.remote.commit(pluginFiles("a", at: "a").merging(pluginFiles("b", at: "b")) { first, _ in first })
        _ = try await setup.store.add(github())
        #expect(try await setup.store.update(.github("o/r")) { _ in }.alreadyLatest)
        let seen = try #require(await setup.store.installed().first?.manifest?.fingerprint)
        try await setup.store.approve(seen, for: "a")
        try put(setup.code("a/data"), ["kept": "1"])
        try await setup.remote.git("rm", "--quiet", "-r", "b")
        let commit = try await setup.remote.commit(
            pluginFiles("a", at: "a", command: "/bin/echo").merging(pluginFiles("c", at: "c")) { first, _ in first }
        )
        let stopped = Stopped()
        let report = try await setup.store.update(.github("o/r")) { names in
            await stopped.record(names, code: setup.text("a/code/.claude-plugin/plugin.json"))
        }
        #expect(report.added == ["c"] && report.missing == ["b"] && report.paused == ["a"])
        #expect(await stopped.names == ["a", "b"])
        #expect(await stopped.code?.contains("/bin/cat") == true)
        #expect(setup.text("a/code/.claude-plugin/plugin.json")?.contains("/bin/echo") == true)
        #expect(setup.text("a/data/kept") == "1")
        let installed = await setup.store.installed()
        #expect(installed.first { $0.name == "b" }?.problem == "仓库里没有它了")
        let a = try #require(installed.first?.record)
        #expect(a.enabled && a.approved == seen)
        #expect(a.source == .github(.init(repo: "o/r", path: "a", commit: commit)))
        #expect(setup.leftovers().sorted() == ["a", "b", "c"])
    }
}

private actor Stopped {
    var names: [String] = []
    var code: String?

    func record(_ names: [String], code: String?) {
        self.names = names
        self.code = code
    }
}
