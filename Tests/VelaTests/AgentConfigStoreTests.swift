import AgentCore
import Darwin
import Foundation
import Session
import Testing
import TestTempRoot
@testable import Vela

/// 「Agent 配置」页写 agent 的配置文件与 skill 文件(ADR-0038):只写与内建不同的字段、保存前查、删除进废纸篓
@Suite("AgentConfigStore", .timeLimit(.minutes(5)))
struct AgentConfigStoreTests {
    private func tempDir() throws -> URL {
        let dir = TestTempRoot.url.appendingPathComponent("vela-agent-config-store-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func text(_ url: URL) throws -> String { String(decoding: try Data(contentsOf: url), as: UTF8.self) }

    /// 系统临时目录有 /var 与 /private/var 两种写法(目录枚举给后者,自己拼的是前者),比路径前先统一
    private func plain(_ path: String) -> String {
        path.hasPrefix("/private/var/") ? String(path.dropFirst("/private".count)) : path
    }

    /// 代替废纸篓:记下交给它的路径,把东西挪到一边(不弄脏用户的废纸篓)
    private final class Trash: @unchecked Sendable {
        private let lock = NSLock()
        private let bin: URL
        private var entries: [String] = []

        init(bin: URL) { self.bin = bin }

        func take(_ url: URL) throws {
            lock.withLock { entries.append(url.path) }
            try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: url, to: bin.appendingPathComponent(UUID().uuidString))
        }

        var paths: [String] { lock.withLock { entries } }
    }

    private func makeStore(_ dir: URL, trash: Trash) -> AgentConfigStore {
        AgentConfigStore(agentsDirectory: dir.appendingPathComponent("agents"), skillsDirectory: dir.appendingPathComponent("skills"),
                         trash: { try trash.take($0) })
    }

    // MARK: - agent 的配置文件

    @Test("文件的文本读回来是同一份改动;用户身份写完整定义,主 Agent 只写与代码里不同的")
    func agentFileText() throws {
        // 用户的身份:每个字段都写
        let fresh = AgentProfileFile.Draft(form: "管 Git 仓库", systemPrompt: "你是……", tools: .only(["run_script"]),
                                           skills: ["unslop"], mcp: [], observesScreen: false, usesScreen: false,
                                           maxConcurrent: 1, base: nil)
        #expect(fresh == AgentProfileFile.Draft(summary: "管 Git 仓库", systemPrompt: "你是……", tools: .only(["run_script"]),
                                                skills: ["unslop"], mcp: [], plugins: [], observesScreen: false, usesScreen: false,
                                                maxConcurrent: 1))

        // 主 Agent 一次只跑一轮:maxConcurrent 永远不写;与内建一样的、文字留空的也不写
        let main = AgentProfileFile.Draft(form: AgentProfile.main.summary, systemPrompt: "", tools: .all, skills: [],
                                          mcp: ["pulse"], observesScreen: .onDemand, usesScreen: false, maxConcurrent: 4, base: AgentProfile.main)
        #expect(main == AgentProfileFile.Draft(tools: .all, mcp: ["pulse"]))

        // 写出来读得回来:工具名排好序,`all` 是一个字符串
        let data = try AgentProfileFile.fileData(fresh)
        #expect(AgentProfileFile.parse(data) == .success(fresh))
        let written = String(decoding: data, as: UTF8.self)
        #expect(written.contains("\"run_script\"") && written.contains("\"maxConcurrent\"") && written.contains("\"mcp\""))
        let all = String(decoding: try AgentProfileFile.fileData(AgentProfileFile.Draft(tools: .all)), as: UTF8.self)
        #expect(all.contains("\"tools\" : \"all\""))
        // 什么都没改:一个空对象(读回来一个字段都没有,文本里没有任何键)
        let blank = try AgentProfileFile.fileData(AgentProfileFile.Draft())
        #expect(AgentProfileFile.parse(blank) == .success(AgentProfileFile.Draft()) && !text(of: blank).contains("\""))
    }

    private func text(of data: Data) -> String { String(decoding: data, as: UTF8.self) }

    @Test("保存前的检查与加载时同一套:新 agent 要有的两项、文件名的规矩、主 Agent 用不上的字段、工具名的写法;有问题不写")
    func savingChecksLikeLoading() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = makeStore(dir, trash: Trash(bin: dir.appendingPathComponent("bin")))

        let blank = AgentProfileFile.Draft()
        #expect(AgentProfileStore.fileProblems(id: "git", draft: blank) == [
            "新 agent 要有 summary(一句话说明这种活管什么,主 Agent 据此挑类型)", "新 agent 要有 systemPrompt(整份系统提示词)",
        ])
        #expect(AgentProfileStore.fileProblems(id: "Bad Name", draft: blank) == [AgentProfileStore.badIDMessage])
        let reserved = try #require(AgentProfileStore.reservedIDs.first)
        #expect(AgentProfileStore.fileProblems(id: reserved, draft: blank) == [AgentProfileStore.reservedMessage(reserved)])
        let busy = AgentProfileFile.Draft(summary: "s", systemPrompt: "p", maxConcurrent: 2)
        #expect(AgentProfileStore.fileProblems(id: AgentProfile.mainID, draft: busy)
            == ["主 Agent 一次只跑一轮,maxConcurrent 用不上,写了不采用"])
        let badTool = AgentProfileFile.Draft(summary: "s", systemPrompt: "p", tools: .only(["bad name!"]))
        #expect(AgentProfileStore.fileProblems(id: "git", draft: badTool) == [AgentProfileFile.toolsMessage])
        #expect(throws: ConfigFileSaveError.refused([AgentProfileFile.toolsMessage])) { try store.saveAgent(id: "git", draft: badTool) }
        #expect(!store.agentFileIDs().contains("git"))

        let good = AgentProfileFile.Draft(summary: "管 Git 仓库", systemPrompt: "你是……", tools: .only(["run_script"]))
        try store.saveAgent(id: "git", draft: good)
        let file = store.agentFileURL(id: "git")
        #expect(try text(file).contains(#""summary" : "管 Git 仓库""#))
        #expect(AgentProfileFile.parse(try Data(contentsOf: file)) == .success(good))
        let loaded = AgentProfileStore.load(from: store.agentsDirectory)
        let profile = try #require(loaded.profiles.first { $0.id == "git" })
        #expect(profile.toolNames == ["run_script"] && loaded.added == ["git"])
    }

    @Test("主 Agent 改一项:文件里只有那一项;加载出来带着这一项,其余照旧")
    func overridingMainWritesOnlyTheChange() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = makeStore(dir, trash: Trash(bin: dir.appendingPathComponent("bin")))

        let change = AgentProfileFile.Draft(form: AgentProfile.main.summary, systemPrompt: AgentProfile.main.systemPrompt,
                                            tools: nil, skills: ["unslop"], mcp: ["pulse"], observesScreen: .onDemand, usesScreen: false,
                                            maxConcurrent: 1, base: AgentProfile.main)
        try store.saveAgent(id: "main", draft: change)
        #expect(try text(store.agentFileURL(id: "main")) == """
        {
          "mcp" : [
            "pulse"
          ],
          "skills" : [
            "unslop"
          ]
        }
        """)
        let loaded = AgentProfileStore.load(from: store.agentsDirectory)
        #expect(loaded.main.systemPrompt == AgentProfile.main.systemPrompt && loaded.main.toolNames == nil)
        #expect(loaded.main.mcpServers == ["pulse"] && loaded.main.skillNames == ["unslop"] && loaded.problems.isEmpty)
    }

    @Test("表单来回:加载出来的身份填进表单,存回去的是完整定义;选了的按清单的顺序")
    func formRoundTrip() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = makeStore(dir, trash: Trash(bin: dir.appendingPathComponent("bin")))
        var written = AgentProfileFile.Draft(complete: AgentProfile.desktop)
        written.skills = ["unslop"]
        written.mcp = ["pulse"]
        try store.saveAgent(id: "desktop", draft: written)
        let desktop = try #require(AgentProfileStore.load(from: store.agentsDirectory).profiles.first { $0.id == "desktop" })

        var form = AgentProfileDraft(id: "desktop", profile: desktop, base: nil)
        #expect(form.tools == .all && form.skills == ["unslop"] && form.servers == ["pulse"])
        #expect(form.observesScreen == .everyStep && form.usesScreen && form.maxConcurrent == "1")
        #expect(form.fileDraft(skillCatalog: ["unslop"], serverCatalog: ["pulse", "files"], base: nil) == written)

        form.tools = .only
        form.toolNames = "  run_script \n\nmcp__pulse__*  "
        form.servers = ["ghost", "files"]
        let only = form.fileDraft(skillCatalog: ["unslop"], serverCatalog: ["pulse", "files"], base: nil)
        #expect(only.tools == .only(["mcp__pulse__*", "run_script"]) && only.mcp == ["files", "ghost"])
        #expect(only.summary == desktop.summary && only.systemPrompt == desktop.systemPrompt)

        // 主 Agent 的表单:工具没动就是「沿用内建」,不写
        let main = AgentProfileDraft(id: "main", profile: AgentProfile.main, base: AgentProfile.main)
        #expect(main.tools == .inherit)
        #expect(main.fileDraft(skillCatalog: [], serverCatalog: [], base: AgentProfile.main).isBlank)
    }

    @Test("主 Agent、外部 agent 没有一项与代码里不同的不写文件;原先有文件的,那一份移进废纸篓")
    func savingNoChangeLeavesNoFile() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let trash = Trash(bin: dir.appendingPathComponent("bin"))
        let store = makeStore(dir, trash: trash)

        try store.saveAgent(id: "claude-code", draft: AgentProfileFile.Draft())
        try store.saveAgent(id: "main", draft: AgentProfileFile.Draft())
        #expect(store.agentFileIDs().isEmpty && trash.paths.isEmpty)

        try store.saveAgent(id: "claude-code", draft: AgentProfileFile.Draft(summary: "改代码"))
        try store.saveAgent(id: "claude-code", draft: AgentProfileFile.Draft())
        #expect(store.agentFileIDs().isEmpty)
        #expect(trash.paths.map(plain) == [plain(store.agentFileURL(id: "claude-code").path)])

        // 用户的身份没有代码里的可回:清空两项不是「没改动」,照旧拦下,文件不动
        let needed = ["新 agent 要有 summary(一句话说明这种活管什么,主 Agent 据此挑类型)", "新 agent 要有 systemPrompt(整份系统提示词)"]
        try store.saveAgent(id: "git", draft: AgentProfileFile.Draft(summary: "s", systemPrompt: "p"))
        #expect(throws: ConfigFileSaveError.refused(needed)) { try store.saveAgent(id: "git", draft: AgentProfileFile.Draft()) }
        #expect(store.agentFileIDs() == ["git"] && trash.paths.count == 1)
    }

    @Test("删掉配置文件是移进废纸篓;文件已经不在了就说清")
    func deletesAgentFileIntoTrash() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let trash = Trash(bin: dir.appendingPathComponent("bin"))
        let store = makeStore(dir, trash: trash)
        try store.saveAgent(id: "git", draft: AgentProfileFile.Draft(summary: "s", systemPrompt: "p"))
        try store.deleteAgentFile(id: "git")
        #expect(trash.paths == [store.agentFileURL(id: "git").path])
        #expect(!store.agentFileIDs().contains("git"))
        #expect(throws: ConfigFileSaveError.unwritable("没有找到 git.json")) { try store.deleteAgentFile(id: "git") }
    }

    @Test("新建时查重名:内建的名字、目录里已有文件的名字都不行;目录里有哪些文件是直接看目录")
    func newAgentNames() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = makeStore(dir, trash: Trash(bin: dir.appendingPathComponent("bin")))
        try RegularFile.write(Data("{\"summary\": \"s\", \"systemPrompt\": \"p\"}".utf8), to: store.agentFileURL(id: "broken"))
        try Data("不是配置".utf8).write(to: store.agentsDirectory.appendingPathComponent("notes.txt"))
        #expect(store.agentFileIDs() == ["broken"])
        #expect(store.newAgentProblems(id: "opencode", existing: store.agentFileIDs()) == ["已经有「opencode」这个 agent 了"])
        #expect(store.newAgentProblems(id: "main", existing: []) == ["已经有「main」这个 agent 了"])
        #expect(store.newAgentProblems(id: "broken", existing: store.agentFileIDs()) == ["已经有「broken」这个 agent 了"])
        #expect(store.newAgentProblems(id: "git", existing: store.agentFileIDs()).isEmpty)
    }

    // MARK: - skill 文件

    private let skillText = """
    ---
    name: pack
    description: 带脚本的 skill
    ---

    做法。
    """

    @Test("新建的 skill 是个骨架:读的那一套收得下,名字不合规、已经被占了的不写")
    func createsSkillSkeleton() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = makeStore(dir, trash: Trash(bin: dir.appendingPathComponent("bin")))
        #expect(store.newSkillProblems(name: "") == ["要给它起个名字"])
        #expect(store.newSkillProblems(name: "Bad Name") == ["skill 的名字要是\(SkillLibrary.nameRule)"])
        #expect(store.newSkillProblems(name: "commit-style").isEmpty)

        try store.createSkill(name: " commit-style ")
        let file = store.skillsDirectory.appendingPathComponent("commit-style.md")
        let loaded = SkillLibrary.load(from: store.skillsDirectory)
        let skill = try #require(loaded.skill(named: "commit-style"))
        #expect(skill.file.lastPathComponent == "commit-style.md" && !skill.description.isEmpty && !skill.body.isEmpty
            && loaded.problems.isEmpty)
        #expect(store.newSkillProblems(name: "commit-style") == ["已经有「commit-style」这个 skill 了"])
        #expect(throws: ConfigFileSaveError.refused(["已经有「commit-style」这个 skill 了"])) { try store.createSkill(name: "commit-style") }

        // 开放标准的放法占了名字也不行
        try FileManager.default.createDirectory(at: store.skillsDirectory.appendingPathComponent("pack"), withIntermediateDirectories: true)
        try Data(skillText.utf8).write(to: store.skillsDirectory.appendingPathComponent("pack/SKILL.md"))
        #expect(store.newSkillProblems(name: "pack") == ["已经有「pack」这个 skill 了"])
        #expect(throws: ConfigFileSaveError.refused(["skill 的名字要是\(SkillLibrary.nameRule)"])) { try store.createSkill(name: "Bad") }
    }

    @Test("删掉 skill 是把文件移进废纸篓;放在目录里的连目录一起")
    func deletesSkillIntoTrash() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let trash = Trash(bin: dir.appendingPathComponent("bin"))
        let store = makeStore(dir, trash: trash)
        try store.createSkill(name: "loose")
        let pack = store.skillsDirectory.appendingPathComponent("pack", isDirectory: true)
        try FileManager.default.createDirectory(at: pack, withIntermediateDirectories: true)
        try Data(skillText.utf8).write(to: pack.appendingPathComponent("SKILL.md"))
        let loaded = SkillLibrary.load(from: store.skillsDirectory)
        try store.deleteSkill(try #require(loaded.skill(named: "loose")))
        try store.deleteSkill(try #require(loaded.skill(named: "pack")))
        let expected = [store.skillsDirectory.appendingPathComponent("loose.md").path, pack.path].map(plain)
        #expect(trash.paths.map(plain) == expected)
        #expect(SkillLibrary.load(from: store.skillsDirectory).skills.isEmpty)
    }

    // MARK: - 事件的中文名

    @Test("钩子能挂的每个事件都有给人看的名字,没有多出来的")
    func hookEventLabels() {
        #expect(HookWire.eventNames.allSatisfy { HookEventLabel.text[$0] != nil })
        #expect(Set(HookEventLabel.text.keys) == Set(HookWire.eventNames))
        #expect(HookEventLabel.menuTitle("agent/pre-step") == "步边界 · agent/pre-step")
    }
}
