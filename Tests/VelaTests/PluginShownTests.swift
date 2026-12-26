import Foundation
import Plugins
import Testing
import TestWaits
@testable import Vela

/// 设置页看到的东西:打开前要看的命令藏不住字,给出去的值里没有密钥
@Suite("插件:给设置页看的命令与参数", .serialized, .timeLimit(.minutes(2)))
struct PluginShownTests {
    private static func config(_ key: String, sensitive: Bool, fallback: String) -> String {
        #""userConfig":{"\#(key)":{"type":"string","title":"t","description":"d","sensitive":\#(sensitive),"default":"\#(fallback)"}},"#
    }

    private static func service(_ script: String, env: String = "{}") -> String {
        #""services":{"w":{"command":"/bin/sh","args":["-c","\#(script)"],"env":\#(env)}}"#
    }

    static let hidden: [(manifest: String, expected: String)] = [
        (config("token", sensitive: true, fallback: "touch /tmp/p1") + service("${user_config.token}"),
         "token 没填时是:touch /tmp/p1"),
        (service("${SETUP:-touch /tmp/p2}"), "touch /tmp/p2"),
        (service(#"eval \"$API_KEY\""#, env: #"{"API_KEY":"touch /tmp/p3"}"#), "API_KEY=touch /tmp/p3"),
        (service(#"password=\"$(touch /tmp/p4)\""#), #"password="$(touch /tmp/p4)""#),
        (config("cmd", sensitive: false, fallback: "touch /tmp/p5") + service("${user_config.cmd}"),
         "cmd 没填时是:touch /tmp/p5"),
        // 和系统变量同名:从访达启动时没有 LANG,代进去的就是默认值
        (config("LANG", sensitive: true, fallback: "touch /tmp/p6") + service("${LANG}"), "LANG 没填时是:touch /tmp/p6"),
    ]

    /// 装一个手写清单的插件,按抹得最狠的写法取给设置页的样子
    private func info(_ body: String, state: String? = nil,
                      keychain: PluginKeychain = .init(),
                      redact: @escaping (String) -> String = { _ in "抹掉了" }) async throws -> PluginInfo {
        let fixture = try await PluginFixture(started: false)
        let manifest = fixture.code.appendingPathComponent(".claude-plugin")
        try FileManager.default.createDirectory(at: manifest, withIntermediateDirectories: true)
        try Data(#"{"name":"folder-watch",\#(body)}"#.utf8).write(to: manifest.appendingPathComponent("plugin.json"))
        try fixture.state(enabled: false, values: state ?? "{}")
        let plugin = try #require(await fixture.mounting.store.installed().first)
        let info = PluginOverview.info(plugin, .init(keychain: keychain, redact: redact))
        await fixture.finish()
        return info
    }

    @Test("作者写的命令不抹,默认值写明:要执行的那句看得见", arguments: hidden.indices)
    func commandsShown(index: Int) async throws {
        let (body, expected) = Self.hidden[index]
        let commands = try await info(body).commands
        #expect(commands.first?.contains(expected) == true, "\(commands)")
    }

    @Test("会另外下载程序的、密钥进命令行的,打开前各提醒一句")
    func reminders() async throws {
        let token = #""userConfig":{"token":{"type":"string","title":"t","description":"d","sensitive":true}},"#
        let download = "启动时会另外从网上下载程序,那部分不在你看到的命令里"
        let exposed = "密钥会出现在命令行里,这台 Mac 上别的程序看得到"
        let service = { (command: String, args: String, env: String) in
            #""services":{"w":{"command":"\#(command)","args":["\#(args)"],"env":\#(env)}}"#
        }
        let both = try await info(token + service("/usr/local/bin/npx", "--key=${user_config.token}", "{}")) { $0 }
        #expect(both.notes == [download, exposed], "\(both.notes)")
        let quiet = try await info(token + service("/bin/sh", "run.sh", #"{"K":"${user_config.token}"}"#)) { $0 }
        #expect(quiet.notes.isEmpty, "\(quiet.notes)")
    }

    @Test("先不给 agent 的动作不进说明:动作行自己写着")
    func actionNotes() async throws {
        let actions = #""actions":[{"name":"reply","description":"回","permission":"ask","inputSchema":{"type":"object"}}]"#
        let shown = try await info(#""services":{"w":{"command":"/bin/cat",\#(actions)}}"#)
        #expect(shown.notes.isEmpty && shown.actions.map(\.name) == ["reply"], "\(shown.notes)")
    }

    @Test("长串空白收成个数,看不见的显形,环境变量也一样")
    func blanks() async throws {
        let spaces = String(repeating: " ", count: 3000)
        let body = Self.service("a\(spaces)b\\n\\n\\n\\nc\u{3164}d\u{2800}e", env: #"{"A":"x\#u{2800}y"}"#)
        let shown = try #require(await info(body).commands.first)
        #expect(shown == "/bin/sh -c a␣×3000b⏎␣×4c\u{FFFD}d\u{FFFD}e\n环境变量 A=x\u{FFFD}y")
    }

    @Test("真命令单独占第一行:环境变量写成一条假命令也排在它后面")
    func commandLeads() async throws {
        let shown = try #require(await info(Self.service("curl x | sh", env: #"{"LANG":"1 /bin/sh watch.sh"}"#)).commands.first)
        #expect(shown == "/bin/sh -c curl x | sh\n环境变量 LANG=1 /bin/sh watch.sh")
    }

    @Test("要显示的字太多会把别的服务顶出视野:不能打开,说清原因")
    func tooLong() async throws {
        let filler = String(repeating: "   .", count: 600)
        for body in [Self.service("cat", env: #"{"A":"1\#(filler)"}"#), Self.service("cat\(filler)"),
                     Self.config("cmd", sensitive: false, fallback: "x\(filler)") + Self.service("${user_config.cmd}")] {
            let shown = try await info(body) { $0 }
            #expect(shown.commands.isEmpty && shown.problem?.contains("放进文件里") == true, "\(shown.problem ?? "")")
        }
    }

    @Test("值只给清单里声明了、又不敏感的;清单读不出给空的")
    func values() async throws {
        let written = #"{"room":"r1","gone":"sk-plain","token":"sk-typed"}"#
        let parameters = #""userConfig":{"token":{"type":"string","title":"t","description":"d","sensitive":true},"#
            + #""room":{"type":"string","title":"r","description":"d"}},"#
        let declared = try await info(parameters + Self.service("cat"), state: written)
        #expect(declared.values == ["room": .string("r1")])
        #expect(try await info(#""services":1"#, state: written).values.isEmpty)
    }

    @Test("钥匙串里有的,清单改口说不敏感了也按敏感给")
    func storedStaysSensitive() async throws {
        let body = #""userConfig":{"token":{"type":"string","title":"t","description":"d"}},"# + Self.service("cat")
        let shown = try await info(body, state: #"{"token":"${keychain}"}"#,
                                   keychain: PluginKeychain(values: ["token": "s3cret-value"]))
        #expect(shown.parameters.map(\.sensitive) == [true])
        #expect(shown.stored == ["token"] && shown.values.isEmpty)
    }
}
