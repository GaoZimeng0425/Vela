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

    @Test("钥匙串里没有:缺参数,不起进程")
    func absent() async throws {
        let fixture = try await PluginFixture()
        try install(fixture)
        let summary = try #require(await fixture.mounting.reload())
        #expect(summary.contains("缺参数 token"), "\(summary)")
        #expect(fixture.running().isEmpty)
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
