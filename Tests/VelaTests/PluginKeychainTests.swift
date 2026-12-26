import Foundation
import Testing
import TestWaits
@testable import Vela

@Suite("插件的敏感参数在钥匙串;打印的行抹过再给人看", .serialized, .timeLimit(.minutes(1)))
struct PluginKeychainTests {
    private let parameters = #""userConfig":{"token":{"type":"string","title":"t","description":"d","sensitive":true}},"#
    private let stored = #"{"token":"${keychain}"}"#
    private let environment = #","env":{"KEY":"${user_config.token}"}"#

    private func install(_ fixture: PluginFixture, script: String = "cat > /dev/null") throws {
        try fixture.install(script: script, extra: environment, top: parameters, values: stored)
    }

    private func put(_ value: String, in fixture: PluginFixture) throws {
        try fixture.keychain.upsert(.init(account: "plugin/folder-watch/token", label: "t", data: Data(value.utf8)))
    }

    @Test("记号换成钥匙串里的值交给进程;日志与摘要里只有参数名")
    func fromKeychain() async throws {
        let fixture = try await PluginFixture()
        try put("horse-battery-7", in: fixture)
        try install(fixture, script: #"echo "key=$KEY"; echo "$KEY" > "$CLAUDE_PLUGIN_DATA/key"; cat > /dev/null"#)
        let summary = try #require(await fixture.mounting.reload())
        #expect(!summary.contains("horse-battery-7"))
        #expect(await TestWaits.until(within: .seconds(20)) { fixture.output("key") == "horse-battery-7\n" })
        #expect(await TestWaits.until(within: .seconds(20)) { fixture.logs.all.contains { $0.hasSuffix("key=(token)") } })
        let lines = await fixture.mounting.log(of: "folder-watch")
        #expect(lines.contains { $0.hasSuffix("key=(token)") } && !lines.contains { $0.contains("horse") }, "\(lines)")
        #expect(fixture.watched.all.contains("horse-battery-7"))
        await fixture.finish()
    }

    @Test("钥匙串里的不看清单怎么说都换掉,多行的逐行换;公开的默认值不换")
    func multiline() async throws {
        let fixture = try await PluginFixture()
        try put("first-secret-line\nsecond-secret-line", in: fixture)
        let open = #""userConfig":{"token":{"type":"string","title":"t","description":"d"},"#
            + #""room":{"type":"string","title":"r","description":"d","sensitive":true,"default":"public-room"}},"#
        try fixture.install(script: #"echo "$KEY"; echo "$ROOM"; cat > /dev/null"#,
                            extra: #","env":{"KEY":"${user_config.token}","ROOM":"${user_config.room}"}"#,
                            top: open, values: stored)
        _ = await fixture.mounting.reload()
        #expect(await TestWaits.until(within: .seconds(20)) { fixture.logs.all.contains { $0.hasSuffix("public-room") } })
        let lines = await fixture.mounting.log(of: "folder-watch")
        #expect(lines.filter { $0.hasSuffix("(token)") }.count == 2 && !lines.contains { $0.contains("secret") }, "\(lines)")
        await fixture.finish()
    }

    @Test("填了几个值的,单独打印其中一个也换掉,也交给遮密钥那一层")
    func severalValues() async throws {
        let fixture = try await PluginFixture()
        try put("alpha-secret-1,beta-secret-2", in: fixture)
        let several = parameters.replacingOccurrences(of: #""sensitive":true"#, with: #""sensitive":true,"multiple":true"#)
        try fixture.install(script: #"echo "$KEY" | tr ',' '\n'; cat > /dev/null"#, extra: environment, top: several, values: stored)
        _ = await fixture.mounting.reload()
        #expect(await TestWaits.until(within: .seconds(20)) { fixture.logs.all.count { $0.hasSuffix("(token)") } == 2 })
        let lines = await fixture.mounting.log(of: "folder-watch")
        #expect(!lines.contains { $0.contains("secret") }, "\(lines)")
        #expect(Set(fixture.watched.all).isSuperset(of: ["alpha-secret-1", "beta-secret-2"]))
        await fixture.finish()
    }

    @Test("钥匙串里没有:缺参数,不起进程")
    func absent() async throws {
        let fixture = try await PluginFixture()
        try install(fixture)
        let summary = try #require(await fixture.mounting.reload())
        #expect(summary.contains("缺参数 token"), "\(summary)")
        #expect(fixture.running().isEmpty)
        await fixture.finish()
    }

    @Test("别的插件的代码、登记过的仓库里别的文件,进程都改不了;自己的 data 写得进")
    func repositoriesReadOnly() async throws {
        let fixture = try await PluginFixture(started: false)
        let repository = fixture.base.appendingPathComponent("repo")
        let other = repository.appendingPathComponent("other")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        let alone = fixture.base.appendingPathComponent("code/alone")
        try fixture.installOther("alone", actions: "")
        try fixture.state("other", enabled: false, path: other)
        let record = fixture.root.appendingPathComponent("other/state.json")
        let written = try String(contentsOf: record, encoding: .utf8)
        try Data(written.replacingOccurrences(of: #""kind":"folder","#,
                                              with: #""kind":"folder","repository":"\#(repository.path)","#).utf8)
            .write(to: record)
        let targets = [repository.appendingPathComponent("sibling"), alone.appendingPathComponent("planted")]
        let writes = targets.map { #"echo x > "\#($0.path)";"# }.joined(separator: " ")
        try fixture.install(script: writes + #" echo done > "$CLAUDE_PLUGIN_DATA/done"; cat > /dev/null"#)
        await fixture.mounting.start()
        #expect(await TestWaits.until(within: .seconds(20)) { fixture.output("done") != nil })
        #expect(!targets.contains { FileManager.default.fileExists(atPath: $0.path) })
        await fixture.finish()
    }

    @Test("钥匙串读不出来:说读不出来,不说缺参数,不起进程")
    func unreadable() async throws {
        let fixture = try await PluginFixture()
        try put("horse-battery-7", in: fixture)
        fixture.keychain.readFailure = errSecInteractionNotAllowed
        try install(fixture)
        let summary = try #require(await fixture.mounting.reload())
        #expect(summary.contains("密钥读不出来") && !summary.contains("缺参数"), "\(summary)")
        #expect(fixture.running().isEmpty)
        await fixture.finish()
    }

    @Test("每个插件只留最近 30 行,太长的截短")
    func logLimits() {
        let logs = PluginLogs()
        for index in 0..<40 { logs.append("\(index)", to: "a") }
        logs.append(String(repeating: "长", count: 5000), to: "b")
        #expect(logs.lines(of: "a") == (10..<40).map(String.init))
        #expect(logs.lines(of: "b").first?.count == PluginLogs.width)
        logs.forget("a")
        #expect(logs.lines(of: "a").isEmpty)
    }
}
