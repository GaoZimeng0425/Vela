import EventCore
import Foundation
import Synchronization
import TestTempRoot
@testable import AgentCore
@testable import Plugins
@testable import Vela

final class PluginCollected<Value: Sendable>: Sendable {
    private let values = Mutex<[Value]>([])
    var all: [Value] { values.withLock { $0 } }
    func add(_ value: Value) { values.withLock { $0.append(value) } }
}

/// 临时目录里的插件根与本机文件夹插件;进程是真的 /bin/sh,入口是真的端口
/// `send_event` 的参数(给按字符串拼调用的假模型用):事件参数写成 JSON 文本
func eventArgs(_ event: String, _ arguments: [String: String] = [:]) -> [String: String] {
    let data = (try? JSONEncoder().encode(arguments)) ?? Data("{}".utf8)
    return ["event": event, "arguments": String(decoding: data, as: UTF8.self)]
}

struct PluginFixture {
    let base: URL
    let root: URL
    let code: URL
    let delivered = PluginCollected<SourceEvent>()
    let watched = PluginCollected<String>()
    let unwatched = PluginCollected<String>()
    let logs = PluginCollected<String>()
    let notices = PluginCollected<String>()
    /// 问过几次环境变量
    let asked = PluginCollected<Int>()
    let keychain = MemoryKeychain()
    let permissions = PermissionState()
    let mounting: PluginMounting
    var agents: AgentConfigStore { Self.agents(in: base) }

    static func agents(in base: URL) -> AgentConfigStore {
        AgentConfigStore(agentsDirectory: base.appendingPathComponent("agents"),
                         skillsDirectory: base.appendingPathComponent("skills"),
                         trash: { try FileManager.default.removeItem(at: $0) })
    }

    /// `onAsk`:第几次问环境变量时插一手
    init(sandbox: (@Sendable (String) async -> Bool)? = nil,
         redact: @escaping @Sendable (String) -> String = { $0 },
         clock: (any PluginClock)? = nil, started: Bool = true, store events: EventStore? = nil,
         onAsk: @escaping @Sendable (Int, URL) -> Void = { _, _ in }, fetcher: PluginFetcher? = nil) async throws {
        base = TestTempRoot.url.appendingPathComponent("plugin-mounting-\(UUID().uuidString)")
        root = base.appendingPathComponent("plugins")
        code = base.appendingPathComponent("code/folder-watch")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let (delivered, watched, unwatched, logs, notices) = (delivered, watched, unwatched, logs, notices)
        let (asked, base) = (asked, base)
        var parts = PluginMounting.Parts(
            root: root, home: base,
            environment: {
                asked.add(1)
                onAsk(asked.all.count, base)
                return ["HOME": "/nowhere", "PATH": "/usr/bin:/bin"]
            },
            deliver: { event in
                delivered.add(event)
                return .duplicate
            },
            watch: watched.add, unwatch: unwatched.add,
            secrets: ConfigSecrets(store: keychain, onValue: watched.add), agents: Self.agents(in: base),
            log: logs.add, notice: notices.add, permissions: permissions)
        // 废纸篓换成临时目录里的
        parts.trash = { url in
            let trash = base.appendingPathComponent("trash")
            try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: url, to: trash.appendingPathComponent(url.lastPathComponent))
        }
        if let fetcher { parts.store = PluginStore(root: root, fetcher: fetcher, trash: parts.trash) }
        if let sandbox { parts.sandboxUsable = sandbox }
        parts.redact = redact
        if let clock { parts.clock = clock }
        if let events { parts.received = { try? events.tally(ofType: "plugin.\($0)", since: $1) } }
        mounting = PluginMounting(parts)
        if started { await mounting.start() }
    }

    func install(_ name: String = "folder-watch", script: String, enabled: Bool = true, extra: String = "",
                 command: String = "/bin/sh", top: String = "", values: String = "{}", more: String = "",
                 in folder: URL? = nil) throws {
        let code = folder ?? code
        let manifest = code.appendingPathComponent(".claude-plugin")
        try FileManager.default.createDirectory(at: manifest, withIntermediateDirectories: true)
        let service = #"{"command":"\#(command)","args":["${CLAUDE_PLUGIN_ROOT}/run.sh"]\#(extra)}"#
        let json = #"{"name":"\#(name)",\#(top)"services":{"watch":\#(service)\#(more)}}"#
        try Data(json.utf8).write(to: manifest.appendingPathComponent("plugin.json"))
        try Data(script.utf8).write(to: code.appendingPathComponent("run.sh"))
        try state(name, enabled: enabled, values: values, path: code)
    }

    func state(_ name: String = "folder-watch", enabled: Bool, values: String = "{}", path: URL? = nil) throws {
        let folder = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let record = #"{"version":1,"source":{"kind":"folder","path":"\#((path ?? code).path)"},"enabled":\#(enabled),"values":\#(values)}"#
        try Data(record.utf8).write(to: folder.appendingPathComponent("state.json"))
    }

    /// 第二个插件:自己的代码目录,只带动作,进程什么也不做
    func installOther(_ name: String, actions: String) throws {
        let other = base.appendingPathComponent("code/\(name)")
        let manifest = other.appendingPathComponent(".claude-plugin")
        try FileManager.default.createDirectory(at: manifest, withIntermediateDirectories: true)
        let json = #"{"name":"\#(name)","services":{"s":{"command":"/bin/cat","actions":[\#(actions)]}}}"#
        try Data(json.utf8).write(to: manifest.appendingPathComponent("plugin.json"))
        try state(name, enabled: true, path: other)
    }

    func output(_ file: String, of name: String = "folder-watch") -> String? {
        try? String(contentsOf: root.appendingPathComponent("\(name)/data/\(file)"), encoding: .utf8)
    }

    func running() -> [PluginLeftovers.Entry] {
        PluginLeftovers(file: root.appendingPathComponent(".running.json")).read()
    }

    func finish() async {
        mounting.stopForExit()
        try? FileManager.default.removeItem(at: base)
    }
}
