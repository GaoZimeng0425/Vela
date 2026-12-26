import Foundation
import Testing
@testable import Plugins

struct PluginRepositoryModelTests {
    @Test func foldersBelongToTheirRepository() {
        #expect(PluginSource.folder("/r/plugins/a", repository: "/r").repository == .folder("/r"))
        #expect(PluginSource.folder("/r/a").repository == .folder("/r/a"))
        #expect(github(path: "x").repository == .github("o/r"))
        #expect(PluginRepository.github("O/R").isSame(as: .github("o/r")))
    }

    @Test(arguments: [
        #"{"version":1,"enabled":true,"source":{"kind":"folder","path":"/a"}}"#,
        #"{"version":1,"enabled":false,"approved":"ab","source":{"kind":"folder","path":"/r/a","repository":"/r"}}"#,
        #"{"version":1,"enabled":false,"source":{"kind":"github","repo":"o/r","path":"p/a","ref":"v/1","commit":"c","scope":"p"}}"#,
    ])
    func recordsRoundTrip(json: String) throws {
        let record = try PluginRecord.decode(Data(json.utf8))
        #expect(try PluginRecord.decode(record.encoded()) == record)
    }

    @Test(arguments: [
        ("https://github.com/o/r/tree/main/my%20dir", github("main", path: "my dir")),
        ("https://github.com/o/r/tree/release%2Fv2/a", github("release", path: "v2/a")),
    ])
    func decodesPercent(input: String, expected: PluginSource) {
        #expect(PluginSource.parse(input, home: "/h") == .success(expected))
    }

    @Test(arguments: [
        "https://github.com/o/r/tree/main/%2e%2e", "https://github.com/o/r/tree/main/a%2F..%2Fb",
        "https://github.com/o/r/tree/main/.GIT", "https://github.com/o/r/tree/main/a%0Ab", "https://github.com/o/r/tree/%zz",
    ])
    func refusesAfterDecoding(input: String) {
        #expect(PluginSource.parse(input, home: "/h") == .failure(.unreadable))
    }

    private func fingerprint(_ services: String, extra: String = "") throws -> String {
        try parsed(manifest(#"{"name":"demo","services":\#(services)\#(extra)}"#)).fingerprint
    }

    @Test func fingerprintFollowsWhatRuns() throws {
        let base = try fingerprint(#"{"s":{"command":"x","args":["a","b"],"env":{"K":"${K}"}}}"#)
        let action = #"{"name":"go","description":"走","inputSchema":{"type":"object"}}"#
        let same = [
            try fingerprint(#"{"renamed":{"env":{"K":"${K}"},"args":["a","b"],"command":"x","actions":[\#(action)]}}"#),
            try fingerprint(#"{"s":{"command":"x","args":["a","b"],"env":{"K":"${K}"}}}"#, extra: #","description":"新说明""#),
        ]
        #expect(same == [base, base])
        let changed = try [
            #"{"s":{"command":"y","args":["a","b"],"env":{"K":"${K}"}}}"#,
            #"{"s":{"command":"x","args":["b","a"],"env":{"K":"${K}"}}}"#,
            #"{"s":{"command":"x","args":["a","b"],"env":{"K":"1"}}}"#,
            #"{"s":{"command":"x","args":["a","b"],"env":{"K2":"${K}"}}}"#,
            #"{"s":{"command":"x","args":["a","b"],"env":{"K":"${K}"}},"t":{"command":"x"}}"#,
        ].map { try fingerprint($0) }
        #expect(Set(changed + [base]).count == 6)
        let server = try fingerprint("{}", extra: #","mcpServers":{"m":{"command":"x"}}"#)
        #expect(server != (try fingerprint("{}", extra: #","mcpServers":{"m":{"command":"y"}}"#)))
    }

    @Test func fingerprintFollowsReferencedDefaults() throws {
        func print(_ value: String, unused: String = "u", reference: String = "${user_config.bin}") throws -> String {
            func parameter(_ key: String, _ given: String) -> String {
                #""\#(key)":{"type":"string","title":"t","description":"d","default":"\#(given)"}"#
            }
            let config = #","userConfig":{\#(parameter("bin", value)),\#(parameter("other", unused))}"#
            return try fingerprint(#"{"s":{"command":"\#(reference)"}}"#, extra: config)
        }
        #expect(try print("/bin/a") != print("/bin/b"))
        #expect(try print("/bin/a", reference: "${bin}") != print("/bin/b", reference: "${bin}"))
        #expect(try print("/bin/a") == print("/bin/a", unused: "changed"))
        let server = #","mcpServers":{"m":{"type":"http","url":"https://${user_config.host}"}},"userConfig":"#
        func remote(_ host: String) throws -> String {
            try fingerprint("{}", extra: server + #"{"host":{"type":"string","title":"t","description":"d","default":"\#(host)"}}"#)
        }
        #expect(try remote("a") != remote("b"))
    }

    /// 从访达启动的 Vela 环境里没有 LANG,这时代进去的是同名参数的默认值
    @Test func fingerprintFollowsDefaultsNamedLikeSystemVariables() throws {
        func print(_ value: String) throws -> String {
            try fingerprint(#"{"s":{"command":"${LANG}"}}"#, extra: #","userConfig":{"LANG":{"type":"string","title":"t","#
                + #""description":"d","default":"\#(value)"}}"#)
        }
        #expect(try print("/bin/a") != print("/bin/b"))
    }

    @Test func movingACommandBetweenServicesAndServersChangesIt() throws {
        let service = try fingerprint(#"{"s":{"command":"x"}}"#)
        #expect(try service != fingerprint("{}", extra: #","mcpServers":{"m":{"command":"x"}}"#))
    }

    @Test func leftoverDirectoryNeedsAWrittenPath() throws {
        let refs = PluginRemoteRefs(tags: ["release": String(repeating: "a", count: 40)])
        #expect(throws: PluginStoreError.repository("仓库里没有「release/v2」这个分支、标签或提交。")) {
            try refs.resolve(ref: "release/v2", path: "")
        }
        #expect(try refs.resolve(ref: "release", path: "v2").path == "v2")
    }

    @Test func parametersKeepWrittenOrder() throws {
        func parameter(_ key: String) -> String {
            #""\#(key)":{"type":"string","title":"{\"x\":1}","description":"d"}"#
        }
        let json = #"{"name":"demo","userConfig":{\#(parameter("zed")),\#(parameter("alpha"))},"#
            + #""channels":[{"server":"s","userConfig":{\#(parameter("mid"))}}],"#
            + #""services":{"s":{"command":"x","args":["${b_late}","${a_late}"]}}}"#
        #expect(try parsed(manifest(json)).parameters.map(\.key) == ["zed", "alpha", "mid", "a_late", "b_late"])
    }
}

struct PluginRepositoryScanTests {
    private func scan(_ files: [String: String]) throws -> ScannedRepository {
        let root = try temporary()
        try put(root, files)
        return PluginRepositoryScanner.scan(root, rootName: "root-name")
    }

    @Test func rootPluginIsTheOnlyOne() throws {
        let files = pluginFiles("solo").merging(pluginFiles("inner", at: "plugins/inner")) { first, _ in first }
        #expect(try scan(files).plugins.map(\.name) == ["solo"])
    }

    @Test func childFoldersIncludingBrokenOnes() throws {
        var files = pluginFiles("a", at: "a").merging(pluginFiles("b", at: "plugins/b")) { first, _ in first }
        files["external_plugins/broken/.claude-plugin/plugin.json"] = #"{"name":"broke","services":1}"#
        files["docs/readme.md"] = "x"
        let found = try scan(files).plugins
        #expect(found.map(\.path) == ["a", "external_plugins/broken", "plugins/b"])
        #expect(found.map(\.name) == ["a", "broke", "b"])
        #expect(found[1].manifest == nil && found[1].problem != nil)
    }

    @Test func marketplaceDecides() throws {
        var files = pluginFiles("a", at: "one/a").merging(pluginFiles("unlisted", at: "unlisted")) { first, _ in first }
        files[".claude-plugin/marketplace.json"] = #"{"plugins":[{"name":"a","source":"./one/a"},"#
            + #"{"name":"gone","source":"./nowhere"},{"name":"out","source":"./../.."},"#
            + #"{"name":"far","source":{"source":"github","repo":"x/y"}}]}"#
        let found = try scan(files)
        #expect(found.plugins.map(\.name) == ["a"])
        #expect(found.skipped.keys.sorted() == ["../..", "far", "nowhere"])
    }

    @Test func linkOutOfTheRepositoryIsSkipped() throws {
        let outside = try temporary("outside")
        try put(outside, pluginFiles("stolen"))
        let root = try temporary()
        try put(root, [".claude-plugin/marketplace.json": #"{"plugins":[{"name":"x","source":"./link"}]}"#])
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("link"), withDestinationURL: outside)
        let found = PluginRepositoryScanner.scan(root, rootName: "r")
        #expect(found.plugins.isEmpty && Array(found.skipped.keys) == ["link"])
    }
}

struct PluginFolderRepositoryTests {
    private func setup() throws -> (store: PluginStore, repository: URL, plugins: URL, bin: URL) {
        let repository = try temporary()
        try put(repository, pluginFiles("a", at: "a").merging(pluginFiles("b", at: "b")) { first, _ in first })
        let plugins = try temporary("plugins")
        let bin = try fakeTrash()
        return (PluginStore(root: plugins, trash: bin.trash), repository, plugins, bin.url)
    }

    @Test func addRegistersEverythingOff() async throws {
        let (store, repository, _, _) = try setup()
        try await store.add("b", record: PluginRecord(source: .folder("/elsewhere/b"), enabled: true))
        let report = try await store.add(.folder(repository.path))
        #expect(report.added == ["a"])
        #expect(report.skipped["b"]?.contains("/elsewhere/b") == true)
        let a = try #require(await store.installed().first { $0.name == "a" })
        #expect(a.record?.enabled == false && a.record?.approved == nil)
        #expect(a.record?.source == .folder(repository.appendingPathComponent("a").path, repository: repository.path))
        #expect(a.manifest?.name == "a" && a.problem == nil)
        await #expect(throws: PluginStoreError.repository("已经加过了,要新的一份点「更新」。")) {
            try await store.add(.folder(repository.path))
        }
    }

    @Test func approveUpdateRemove() async throws {
        let (store, repository, plugins, bin) = try setup()
        _ = try await store.add(.folder(repository.path))
        let seen = try #require(await store.installed().first?.manifest?.fingerprint)
        try await store.approve(seen, for: "a")
        try await store.setReportInstruction("只说要紧的", for: "a")
        try put(repository, pluginFiles("a", at: "a", command: "/bin/echo"))
        try put(repository, pluginFiles("c", at: "c"))
        try FileManager.default.removeItem(at: repository.appendingPathComponent("b"))
        let report = try await store.update(.folder(repository.path)) { _ in Issue.record("本机文件夹不换代码") }
        #expect(report.added == ["c"] && report.missing == ["b"] && report.paused == ["a"])
        let installed = await store.installed()
        #expect(installed.first { $0.name == "b" }?.problem == "仓库里没有它了")
        let a = try #require(installed.first { $0.name == "a" }?.record)
        #expect(a.enabled && a.approved == seen && a.reportInstruction == "只说要紧的")
        #expect(try await store.remove(.folder(repository.path)) == ["a", "b", "c"])
        #expect(await store.installed().isEmpty)
        #expect(trashed(bin) == ["a", "b", "c"])
        #expect(FileManager.default.fileExists(atPath: repository.appendingPathComponent("a/run.sh").path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: plugins.path).isEmpty)
    }

    @Test func oldStagingIsCleared() async throws {
        let (store, _, plugins, _) = try setup()
        for name in [".staging-old", ".staging-new"] {
            try put(plugins, [name + "/x": "x"])
        }
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -3700)],
                                              ofItemAtPath: plugins.appendingPathComponent(".staging-old").path)
        _ = await store.installed()
        #expect(try FileManager.default.contentsOfDirectory(atPath: plugins.path) == [".staging-new"])
    }
}
