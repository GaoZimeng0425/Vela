import AgentCore
import CommonTools
import EventCore
import Foundation
import MCPServer
import Session
import Testing
import TestTempRoot
@testable import Plugins
@testable import StatusSurface
@testable import Vela

/// 随应用自带的 vela-help(ADR-0030 第 4 节):各处取得到、同名用户优先;正文里的示例与名字对着代码查,过时了就红。
@Suite("BuiltinSkill", .timeLimit(.minutes(1)))
struct BuiltinSkillTests {
    private var body: String { BuiltinSkills.velaHelp.body }

    private func emptyDirectory() -> URL {
        TestTempRoot.url.appendingPathComponent("vela-builtin-\(UUID().uuidString)")
    }

    // MARK: - 接法

    @Test("没有 skills 目录:目录里列着 vela-help,load_skill 取得到正文,$ 点名附正文;只管文件的那个口不列它")
    func availableWithoutDirectory() async {
        let directory = emptyDirectory()
        let skills = MainAgentSkills(directory: directory)
        #expect(await skills.render().contains("- vela-help:"))
        let result = skills.loadResult("vela-help")
        #expect(result.ok && result.detail.contains(body))
        #expect(await skills.note(for: "$vela-help 怎么接 MCP").contains(body))
        #expect(SkillLibrary.loadFiles(from: directory).skills.isEmpty)
        #expect(SkillLibrary.promptSection(named: ["vela-help"], from: SkillLibrary.load(from: directory)).contains(body))
    }

    @Test("同名文件用用户那份;那份坏了的用自带的,并报出来")
    func userFileOverrides() throws {
        let directory = emptyDirectory()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent("vela-help.md")
        try Data("---\nname: vela-help\ndescription: 我的\n---\n我的正文\n".utf8).write(to: file)
        let mine = SkillLibrary.load(from: directory)
        #expect(mine.skills.map(\.name) == ["vela-help"])
        #expect(mine.skill(named: "vela-help")?.body == "我的正文")

        try Data("没有 front-matter".utf8).write(to: file)
        let broken = SkillLibrary.load(from: directory)
        #expect(broken.skill(named: "vela-help")?.body == body)
        #expect(broken.problem(for: "vela-help") != nil)
    }

    @Test("正文不超过 6500 字,说明不超过开放标准的上限")
    func size() {
        #expect(body.count <= 6_500)
        #expect(BuiltinSkills.velaHelp.description.count <= SkillLibrary.maxDescriptionLength)
    }

    // MARK: - 示例

    /// 正文里的代码块:``` 后面写「语言 文件名」,按文件名取
    private var examples: [String: String] {
        var found: [String: String] = [:]
        var name: String?
        var lines: [String] = []
        for line in body.components(separatedBy: "\n") {
            if line.hasPrefix("```") {
                if let open = name {
                    found[open] = lines.joined(separator: "\n")
                    name = nil
                } else {
                    name = line.split(separator: " ").last.map(String.init)
                    lines = []
                }
            } else if name != nil {
                lines.append(line)
            }
        }
        return found
    }

    private func example(_ name: String) throws -> Data {
        Data(try #require(examples[name], "正文里没有 \(name) 的示例").utf8)
    }

    /// triggers.json 的示例,占位的密钥换成够长的
    private func triggersWithSecret() throws -> Data {
        let text = String(decoding: try example("triggers.json"), as: UTF8.self)
        return Data(text.replacingOccurrences(of: "<随机串>", with: String(repeating: "a", count: 32)).utf8)
    }

    @Test("示例一个不多一个不少:加了新示例要在这里接上解析")
    func exampleList() {
        #expect(Set(examples.keys) == [
            "triggers.json", "mcp.json", "hooks.json", "agents/main.json", "agents/git.json", "skills/commit-style.md",
            "routes.json", "plugin.json", "plugins/folder-watch/state.json",
        ])
    }

    @Test("triggers.json、mcp.json、hooks.json 的示例被各自的解析器接受")
    func configExamples() throws {
        // 占位的密钥故意短于下限:照抄整份会被拒,不会建出一个密钥人人知道的 webhook
        #expect(throws: TriggerConfigErrors.self) { try TriggerConfig.parse(example("triggers.json")).get() }
        let triggers = try TriggerConfig.parse(triggersWithSecret()).get()
        #expect(triggers.webhooks.count == 1 && triggers.schedules.count == 1)
        #expect(try MCPConfig.parse(example("mcp.json")).get().servers.count == 2)
        #expect(try HookConfig.parse(example("hooks.json")).get().rules.count == 1)
    }

    @Test("agent 与 skill 的示例能被采用")
    func agentAndSkillExamples() throws {
        #expect(AgentProfileStore.fileProblems(id: "main", in: try example("agents/main.json")) == [])
        #expect(AgentProfileStore.fileProblems(id: "git", in: try example("agents/git.json")) == [])
        let text = String(decoding: try example("skills/commit-style.md"), as: UTF8.self)
        _ = try SkillLibrary.parse(text, expectedName: "commit-style", file: URL(fileURLWithPath: "/commit-style.md")).get()
    }

    @Test("routes.json 的示例过得了校验,去处与默认表一样")
    func routesExample() throws {
        let written = try JSONDecoder().decode(RouteTable.self, from: example("routes.json"))
        let table = PluginRoutes.completing(written)
        let triggers = try TriggerConfig.parse(triggersWithSecret()).get()
        let problems = RouteValidator.validate(table, rules: BuiltinRoutes.routeRules(for: triggers).all)
        #expect(problems.filter { $0.severity == .error }.isEmpty, "\(problems)")

        let defaults = BuiltinRoutes.table
        let types = Set(defaults.routes.map(\.from)).map { $0.replacingOccurrences(of: "*", with: "x") }
        for type in types {
            #expect(Set(table.targets(forType: type, source: "main")) == Set(defaults.targets(forType: type, source: "main")), "\(type)")
        }
    }

    @Test("插件的清单与 state.json 示例读得进")
    func pluginExamples() throws {
        let manifest = try example("plugin.json")
        let parsed = try PluginManifest.parse(folderName: "folder-watch",
                                              read: { $0 == ".claude-plugin/plugin.json" ? manifest : nil },
                                              list: { _ in nil }).get()
        #expect(parsed.name == "folder-watch" && parsed.services.count == 1)
        #expect(try PluginRecord.decode(example("plugins/folder-watch/state.json")).enabled)
    }

    // MARK: - 名字

    private func matches(_ pattern: String) throws -> Set<String> {
        let regex = try NSRegularExpression(pattern: pattern)
        let range = NSRange(body.startIndex..., in: body)
        return Set(regex.matches(in: body, range: range).compactMap { match in
            Range(match.range(at: 1), in: body).map { String(body[$0]) }
        })
    }

    @Test("提到的设置页页名都在")
    func settingsPages() throws {
        let mentioned = try matches("设置「([^」]+)」")
        #expect(!mentioned.isEmpty)
        #expect(mentioned.subtracting(SettingsPage.allCases.map(\.title)) == [])
    }

    @Test("提到的 / 命令都在,对话窗口的命令也都写到了")
    func slashCommands() throws {
        let mentioned = try matches("`(/[a-z]+(?: [a-z]+)?)`")
        let commands = ComposerCommands.suggestions(currentEffort: "high", compactAvailable: true, reloadAvailable: true,
                                                    resumeAvailable: true).map(\.title)
        #expect(mentioned == Set(commands))
    }

    @Test("提到的工具名与权限档名都在")
    func toolAndModeNames() throws {
        // 定时的四个工具由 feature/schedule-tools 定义,合进来之后换成代码里的常量
        let schedule: Set<String> = ["schedule_create", "schedule_list", "schedule_view", "schedule_edit"]
        let known = MainAgentToolName.all.union([RunScriptTool().name]).union(schedule)
        // 反引号里带下划线的小写词当工具名查
        #expect(try matches("`([a-z]+(?:_[a-z]+)+)`").subtracting(known) == [])
        for mode in PermissionMode.allCases { #expect(body.contains("\(mode.title)("), "\(mode.title)") }
    }

    @Test("审批卡写到的按钮与卡上的一样,一个不多一个不少")
    func approvalButtons() throws {
        let line = try #require(body.components(separatedBy: "\n").first { $0.hasPrefix("- 审批卡:") })
        let listed = line.dropFirst("- 审批卡:".count).prefix { $0 != ";" && $0 != "。" }
        let names = listed.replacingOccurrences(of: "\\([^)]*\\)", with: "", options: .regularExpression)
            .components(separatedBy: "、")
        #expect(names == GateButton.Role.allCases.map(\.title))
    }

    @Test("Webhook 必带的两个头都写到了")
    func webhookHeaders() throws {
        for fields in [WebhookRequest.deliveryFields, WebhookRequest.signatureFields] {
            #expect(body.lowercased().contains(try #require(fields.first)), "\(fields)")
        }
    }
}
