import Foundation
import Plugins

/// 样例插件:界面预览与出图用,每种状态一个。什么都不做
struct SamplePlugins: PluginControlling {
    var repositories = SamplePlugins.all

    func overview() async -> [PluginRepositoryInfo] { repositories }
    func changes() -> AsyncStream<Void> { AsyncStream { $0.finish() } }
    func add(_: String) async -> Result<PluginRepositoryChange, PluginControlError> { .failure(.sample) }
    func update(_: PluginRepositoryID) async -> Result<PluginRepositoryChange, PluginControlError> { .failure(.sample) }
    func remove(_: PluginRepositoryID) async -> Result<Void, PluginControlError> { .failure(.sample) }
    func setEnabled(_: Bool, plugin _: String) async -> Result<Void, PluginControlError> { .failure(.sample) }
    func save(_: PluginEdit, plugin _: String) async -> Result<Void, PluginControlError> { .failure(.sample) }
    func restart(_: String) async {}
    func log(of _: String) async -> [String] { ["已连上 Slack", "收到 1 条消息"] }

    static var all: [PluginRepositoryInfo] {
        [
            PluginRepositoryInfo(id: .github("example/vela-plugins"), title: "example/vela-plugins",
                                 commit: "a1b2c3d4e5f6a7b8", plugins: [
                                     slack(),
                                     plugin("gmail", "Gmail", enabled: false, state: .off, review: .firstOpen),
                                     plugin("github", "GitHub", enabled: false, state: .off, review: .commandsChanged),
                                     plugin("calendar", "日历", enabled: false, state: .off),
                                     plugin("notion", "Notion", enabled: false, state: .needsConfig(missing: ["token"]), parameters: parameters, stored: []),
                                 ]),
            PluginRepositoryInfo(id: .folder("/Users/me/plugins"), title: "plugins", commit: nil, plugins: [
                plugin("starting", "刚启动", state: .launched(at: Date().addingTimeInterval(3600), lostAt: nil)),
                plugin("waiting", "还没接入", state: .launched(at: .distantPast, lostAt: nil), actions: [reply]),
                plugin("quiet", "只报事", state: .launched(at: .distantPast, lostAt: nil)),
                plugin("lost", "断开的", state: .launched(at: .distantPast, lostAt: Date(timeIntervalSince1970: 0))),
                plugin("retrying", "在重启", state: .failed(PluginFailure(reason: "端口被占用", retryAt: Date().addingTimeInterval(8), attempt: 2))),
                plugin("dead", "停下的", state: .failed(PluginFailure(reason: "10 分钟里退出了 5 次", retryAt: nil, attempt: 5))),
                plugin("broken", "清单坏了", enabled: false, state: .off, problem: "plugin.json 读不出"),
            ]),
        ]
    }

    static func setAside(_ id: String, _ title: String, reason: String) -> PluginInfo {
        plugin(id, title, enabled: false, state: .off, problem: reason, isUsable: false)
    }

    /// 像官方合集那样的大仓库:几十个能用的,一批 Vela 用不了的
    static var large: PluginRepositoryInfo {
        let usable = (1...29).map { index in
            plugin("tool-\(index)", "工具 \(index)", enabled: index <= 3,
                   state: index <= 3 ? .connected(services: 1) : .off, review: index <= 3 ? nil : .firstOpen)
        }
        // 两种用不了的:清单里没有能用的,和只带 MCP、skill 的
        let unusable = (1...13).map { index in
            setAside("commands-\(index)", "只带命令 \(index)",
                     reason: PluginManifestError.nothingUsable(["commands"]).message)
        } + (1...13).map { index in
            setAside("tools-\(index)", "只带 MCP \(index)", reason: PluginManifestError.nothingUsable(["mcpServers", "skills"]).message)
        }
        return PluginRepositoryInfo(id: .github("example/official"), title: "example/official",
                                    commit: "0f1e2d3c4b5a", plugins: usable + unusable)
    }

    /// 加完那个大仓库:登记 55 个、跳过 261 个
    static var largeChange: PluginRepositoryChange {
        let skipped = (1...261).map { ("elsewhere-\($0)", "合集清单把它指到了别的仓库,没有登记") }
        return PluginRepositoryChange(id: large.id, added: large.plugins.map(\.id),
                                      skipped: Dictionary(uniqueKeysWithValues: skipped))
    }

    static func slack(review: PluginReview? = nil) -> PluginInfo {
        plugin("slack", "Slack", enabled: review == nil, state: review == nil ? .connected(services: 1) : .off,
               review: review, actions: actions,
               parameters: parameters, stored: ["token"])
    }

    /// 参数照真的清单读出来:`PluginParameter` 只有读清单这一个来处
    static var parameters: [PluginParameter] {
        let manifest = """
        {"name": "slack", "services": {"serve": {"command": "serve"}}, "userConfig": {
          "token": {"type": "string", "title": "App Token", "description": "Slack 应用的令牌",
                    "required": true, "sensitive": true},
          "channels": {"type": "string", "title": "频道", "description": "只报这些频道的消息;不填就全报", "multiple": true},
          "interval": {"type": "number", "title": "多久看一次(秒)", "description": "隔几秒收一次新消息", "default": 15, "min": 5, "max": 3600}
        }}
        """
        let parsed = PluginManifest.parse(folderName: "slack",
                                          read: { $0.hasSuffix("plugin.json") ? Data(manifest.utf8) : nil },
                                          list: { _ in nil })
        guard case .success(let value) = parsed else { return [] }
        return value.parameters
    }

    private static var reply: PluginActionInfo {
        PluginActionInfo(name: "reply", summary: "在 Slack 里回一条消息", suggested: nil, highRisk: true)
    }

    /// 权限那一列的几种样子:默认高危、选了直接允许的高危(说明长)、作者建议每次都问与不允许
    private static var actions: [PluginActionInfo] {
        [reply,
         PluginActionInfo(name: "send_message", summary: "往指定频道发一条新消息,可以带附件与提及;频道不存在时什么也不发,并说明原因。发出去的消息撤不回,长一点的会自动分成几条",
                          suggested: .allow, permission: .allow, highRisk: true),
         PluginActionInfo(name: "read_history", summary: "读最近的消息", suggested: .ask, permission: .ask),
         PluginActionInfo(name: "archive_channel", summary: "归档一个频道", suggested: .deny, permission: .deny)]
    }

    static func plugin(_ id: String, _ title: String, enabled: Bool = true, state: PluginState,
                       problem: String? = nil, isUsable: Bool = true, review: PluginReview? = nil,
                       actions: [PluginActionInfo] = [], parameters: [PluginParameter] = [],
                       values: [String: PluginValue] = [:], stored: Set<String> = [],
                       agents: [String]? = nil, fingerprint: String? = nil) -> PluginInfo {
        PluginInfo(id: id, title: title, version: "0.1.0", summary: "样例插件", enabled: enabled, state: state,
                   problem: problem, isUsable: isUsable, review: review, fingerprint: fingerprint ?? "sample-\(id)",
                   commands: ["/usr/bin/python3 -u /Users/me/.vela/plugins/\(id)/code/serve.py"], actions: actions,
                   parameters: parameters, values: values, stored: stored, reportInstruction: nil,
                   agents: agents ?? (review == .firstOpen ? [] : ["main"]), notes: [])
    }
}

extension PluginControlError {
    static let sample = PluginControlError(message: "样例,什么都不做")
}
