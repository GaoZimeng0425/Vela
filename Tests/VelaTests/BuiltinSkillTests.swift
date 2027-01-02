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

/// 出厂的 vela-help(ADR-0064 第 13 条):正文里的示例与名字对着代码查,过时了就红。写进用户目录的行为在 HomeSeedTests
@Suite("BuiltinSkill", .timeLimit(.minutes(5)))
struct BuiltinSkillTests {
    private let skill: Skill?
    private var body: String { skill?.body ?? "" }

    init() {
        skill = try? SkillLibrary.parse(BuiltinSkills.velaHelpFile, expectedName: BuiltinSkills.velaHelpName,
                                        file: URL(fileURLWithPath: "/vela-help.md")).get()
    }

    @Test("解得出;正文不超过 6500 字,说明不超过开放标准的上限")
    func size() throws {
        let skill = try #require(skill)
        #expect(skill.body.count <= 6_500)
        #expect(skill.description.count <= SkillLibrary.maxDescriptionLength)
    }

    @Test("改了正文就得记一版:末行的哈希对得上现在的全文,版本号递增且没超过初始化版本")
    func history() throws {
        let history = BuiltinSkills.velaHelpHistory
        let latest = try #require(history.last)
        #expect(latest.hash == HomeSeed.hash(Data(BuiltinSkills.velaHelpFile.utf8)),
                "正文改了:在 velaHelpHistory 末尾添一行,并提高 HomeSeed.version")
        // 旧行不改:改了正文却直接改末行哈希,装着第 1 版的就换不到新版
        #expect(history.first?.hash == "9854160d5f1e6765bd8d1f3c23a6fcd548db2a6672e1fcf746ae9529b3858bd9")
        let versions = history.map(\.version)
        #expect(zip(versions, versions.dropFirst()).allSatisfy { $0 < $1 })
        #expect(latest.version <= HomeSeed.version, "提高 HomeSeed.version,老安装才换得到新版")
        #expect(Set(history.map(\.hash)).count == history.count)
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
            "routes.json", "plugin.json",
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

    @Test("routes.json 的示例补上系统几类后过得了校验,去处与出厂表一样")
    func routesExample() throws {
        let written = try JSONDecoder().decode(RouteTable.self, from: example("routes.json"))
        let table = RouteEdits.completingSystem(written)
        let triggers = try TriggerConfig.parse(triggersWithSecret()).get()
        let problems = RouteValidator.validate(table, rules: BuiltinRoutes.routeRules(for: triggers).all)
        #expect(problems.filter { $0.severity == .error }.isEmpty, "\(problems)")

        let defaults = BuiltinRoutes.table
        let types = Set(defaults.routes.map(\.from)).map { $0.replacingOccurrences(of: "*", with: "x") }
        for type in types {
            #expect(Set(table.targets(forType: type, source: "main")) == Set(defaults.targets(forType: type, source: "main")), "\(type)")
        }
    }

    @Test("插件的清单示例读得进")
    func pluginExample() throws {
        let manifest = try example("plugin.json")
        let parsed = try PluginManifest.parse(folderName: "folder-watch",
                                              read: { $0 == ".claude-plugin/plugin.json" ? manifest : nil },
                                              list: { _ in nil }).get()
        #expect(parsed.name == "folder-watch" && parsed.services.count == 1)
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
                                                    resumeAvailable: true, dreamAvailable: true).map(\.title)
        #expect(mentioned == Set(commands))
    }

    @Test("提到的工具名与权限档名都在")
    func toolAndModeNames() throws {
        // `all` 是只读规划档也给的那些,建与改定时的另加
        let known = MainAgentToolName.all.union([MainAgentToolName.scheduleCreate, MainAgentToolName.scheduleEdit, RunScriptTool().name])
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
