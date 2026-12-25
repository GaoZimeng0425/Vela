import Foundation
import Testing
import TestTempRoot
@testable import Plugins

private func temporaryDirectory() throws -> URL {
    let url = TestTempRoot.url.appendingPathComponent("plugins-\(UUID().uuidString.prefix(8))", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func put(_ text: String, at path: String, in root: URL) throws {
    let url = root.appendingPathComponent(path)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(text.utf8).write(to: url)
}

private func permissions(_ url: URL) throws -> Int? {
    try (FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue
}

private let watchManifest = #"{"name": "watch", "displayName": "盯", "services": {"s": {"command": "x"}}}"#

private struct Fixture {
    let root: URL
    let folder: URL
    let store: PluginStore

    init() throws {
        let base = try temporaryDirectory()
        root = base.appendingPathComponent("plugins")
        folder = base.appendingPathComponent("source")
        try put(watchManifest, at: ".claude-plugin/plugin.json", in: folder)
        store = PluginStore(root: root)
    }

    func record(enabled: Bool = true) -> PluginRecord {
        PluginRecord(title: "盯", source: .folder(folder.path), installedAt: "2026-12-25T12:00:00+08:00",
                     enabled: enabled, values: ["a": .string("${keychain}"), "n": .number(3), "b": .bool(false), "l": .list(["x"])],
                     reportInstruction: "只说要紧的")
    }
}

struct PluginStoreTests {
    @Test func addsAndReadsBack() async throws {
        let fixture = try Fixture()
        try await fixture.store.add("watch", record: fixture.record())
        let installed = await fixture.store.installed()
        let plugin = try #require(installed.first)
        #expect(installed.count == 1)
        #expect(plugin.name == "watch")
        #expect(plugin.record == fixture.record())
        #expect(plugin.manifest?.title == "盯")
        #expect(plugin.problem == nil)
        #expect(plugin.codeDirectory.path == fixture.folder.path)
        #expect(plugin.dataDirectory.path == fixture.root.appendingPathComponent("watch/data").path)
        #expect(try permissions(fixture.root) == 0o700)
        #expect(try permissions(fixture.root.appendingPathComponent("watch")) == 0o700)
        #expect(try permissions(fixture.root.appendingPathComponent("watch/state.json")) == 0o600)
        #expect(FileManager.default.fileExists(atPath: plugin.dataDirectory.path))
    }

    @Test func refusesSecondPluginOfSameName() async throws {
        let fixture = try Fixture()
        try await fixture.store.add("watch", record: fixture.record())
        let error = await #expect(throws: PluginStoreError.self) {
            try await fixture.store.add("watch", record: fixture.record())
        }
        #expect(error?.message == "已经装了一个叫「watch」的插件(来自 \(fixture.folder.path))。先删掉它,再装这个。")
    }

    @Test func refusesNamesThatEscape() async throws {
        let fixture = try Fixture()
        await #expect(throws: PluginStoreError.self) {
            try await fixture.store.add("../x", record: fixture.record())
        }
        #expect(!FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("../x").path))
    }

    @Test func changesEnabledAndValuesWithoutTouchingTheRest() async throws {
        let fixture = try Fixture()
        try await fixture.store.add("watch", record: fixture.record())
        try await fixture.store.setEnabled(false, for: "watch")
        try await fixture.store.setValues(["n": .number(9)], for: "watch")
        let record = try #require(await fixture.store.installed().first?.record)
        #expect(record.enabled == false)
        #expect(record.values == ["n": .number(9)])
        #expect(record.reportInstruction == "只说要紧的")
        await #expect(throws: PluginStoreError.self) { try await fixture.store.setEnabled(true, for: "absent") }
    }

    /// 手写的 state.json:只写要紧的几项
    @Test func readsHandWrittenState() async throws {
        let fixture = try Fixture()
        try put(#"{"version": 1, "enabled": true, "source": {"kind": "folder", "path": "\#(fixture.folder.path)"}}"#,
                at: "watch/state.json", in: fixture.root)
        let plugin = try #require(await fixture.store.installed().first)
        #expect(plugin.record?.enabled == true)
        #expect(plugin.record?.values == [:])
        #expect(plugin.manifest?.name == "watch")
    }

    @Test(arguments: [
        ("{", "state.json 读不出:"),
        (#"{"version": 2, "enabled": true, "source": {"kind": "folder", "path": "/x"}}"#, "state.json 读不出:version 只认得 1"),
        (#"{"version": 1, "source": {"kind": "folder", "path": "/x"}}"#, "state.json 读不出:缺 enabled"),
        (#"{"version": 1, "enabled": true, "source": {"kind": "folder", "path": "/x"}, "permissions": {}}"#,
         "state.json 读不出:有不认识的字段「permissions」"),
        (#"{"version": 1, "enabled": true, "source": {"kind": "ftp"}}"#, "state.json 读不出:source 写得不对"),
        (#"{"version": 1, "enabled": true, "title": 1, "source": {"kind": "folder", "path": "/x"}}"#, "state.json 读不出:title 要是文字"),
        (#"{"version": 1, "enabled": true, "installedAt": 1, "source": {"kind": "folder", "path": "/x"}}"#,
         "state.json 读不出:installedAt 要是文字"),
        (#"{"version": 1, "enabled": true, "reportInstruction": ["a"], "source": {"kind": "folder", "path": "/x"}}"#,
         "state.json 读不出:reportInstruction 要是文字"),
        (#"{"version": 1, "enabled": true, "source": {"kind": "folder", "path": "/x", "ref": "main"}}"#,
         "state.json 读不出:source 里有不认识的字段「ref」"),
        (#"{"version": 1, "enabled": true, "source": {"kind": "github", "repo": "o/r", "branch": "x"}}"#,
         "state.json 读不出:source 里有不认识的字段「branch」"),
        (#"{"version": 1, "enabled": true, "source": {"kind": "github", "repo": "o/r", "commit": 7}}"#,
         "state.json 读不出:source.commit 要是文字"),
    ])
    func brokenStateStopsOnlyThatPlugin(text: String, problem: String) async throws {
        let fixture = try Fixture()
        try await fixture.store.add("watch", record: fixture.record())
        try put(text, at: "broken/state.json", in: fixture.root)
        let installed = await fixture.store.installed()
        #expect(installed.map(\.name) == ["broken", "watch"])
        #expect(installed[0].problem?.hasPrefix(problem) == true)
        #expect(installed[0].record == nil)
        #expect(installed[1].problem == nil)
    }

    @Test func reportsMissingFolderAndNameMismatch() async throws {
        let fixture = try Fixture()
        try await fixture.store.add("other", record: fixture.record())
        var plugin = try #require(await fixture.store.installed().first)
        #expect(plugin.problem == "state.json 所在的目录叫「other」,清单里的名字是「watch」,两个要一样。")
        #expect(plugin.manifest == nil)
        try FileManager.default.removeItem(at: fixture.folder)
        plugin = try #require(await fixture.store.installed().first)
        #expect(plugin.problem == "找不到文件夹 \(fixture.folder.path)")
    }

    @Test func skipsHiddenEntriesAndFiles() async throws {
        let fixture = try Fixture()
        try put("{}", at: ".running.json", in: fixture.root)
        try put("{}", at: ".staging-1/state.json", in: fixture.root)
        #expect(await fixture.store.installed().isEmpty)
        #expect(await PluginStore(root: fixture.root.appendingPathComponent("none")).installed().isEmpty)
    }

    @Test func directoryReaderStaysInsideAndHasSizeLimit() throws {
        let base = try temporaryDirectory()
        let inside = base.appendingPathComponent("inside")
        try put("secret", at: "outside.txt", in: base)
        try put("ok", at: "a.txt", in: inside)
        try put(String(repeating: "x", count: PluginDirectory.fileLimit + 1), at: "big.txt", in: inside)
        try FileManager.default.createSymbolicLink(at: inside.appendingPathComponent("link.txt"),
                                                   withDestinationURL: base.appendingPathComponent("outside.txt"))
        let directory = PluginDirectory(root: inside)
        #expect(directory.read("a.txt") == Data("ok".utf8))
        #expect(directory.read("link.txt") == nil)
        #expect(directory.read("../outside.txt") == nil)
        #expect(directory.read("big.txt") == nil)
        #expect(directory.list("") == ["a.txt", "big.txt", "link.txt"])
        #expect(directory.list("..") == nil)
    }
}
