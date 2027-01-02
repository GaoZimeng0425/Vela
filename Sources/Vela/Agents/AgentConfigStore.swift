import Darwin
import Foundation
import Session

/// 「Agent 配置」页写 agent 配置文件与 skill 文件的地方(ADR-0038):`~/.vela/agents`、`~/.vela/skills`。
/// 读照旧走 `AgentProfileStore` 与 `SkillLibrary`(与开工时用的是同一套);写只经这里。
/// 写完要重新加载一次才生效(`AgentConfigSettingsModel` 做):下一件任务用新的 agent 配置与 skill
struct AgentConfigStore: Sendable {
    let agentsDirectory: URL
    let skillsDirectory: URL
    /// 删除:把文件移进废纸篓(撤得回);测试换成别的
    var trash: @Sendable (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }

    static func live() -> AgentConfigStore {
        AgentConfigStore(agentsDirectory: VelaHome.url("agents"), skillsDirectory: VelaHome.url("skills"))
    }

    // MARK: - 读

    func readAgents() -> AgentProfileStore.Loaded { AgentProfileStore.load(from: agentsDirectory) }

    func readSkills() -> SkillLibrary.Loaded { SkillLibrary.load(from: skillsDirectory) }

    /// `~/.vela/agents` 里有哪些配置文件(文件名去掉 .json;读不出的也在内,所以能从清单里删掉)
    func agentFileIDs() -> Set<String> {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: agentsDirectory.path)) ?? []
        return Set(names.filter { $0.lowercased().hasSuffix(".json") }.map { ($0 as NSString).deletingPathExtension })
    }

    // MARK: - agent 的配置文件

    func agentFileURL(id: String) -> URL { agentsDirectory.appendingPathComponent("\(id).json") }

    /// 新建一个 agent 时名字能不能用:已有同名的(代码里的,或目录里已有它的文件)都不行。`existing` 是 `agentFileIDs()` 读到的
    func newAgentProblems(id: String, existing: Set<String>) -> [String] {
        let builtin = id == AgentProfile.mainID || AgentProfile.externalWorkers.contains { $0.id == id }
        return builtin || existing.contains(id) ? ["已经有「\(id)」这个 agent 了"] : []
    }

    /// 写一个 agent 的配置文件:先按加载时那一套查一遍,有问题不写;过了原子写(`ConfigFile.save`)。
    /// 主 Agent、外部 agent 没有一项与代码里不同的不写文件,已有的那一份移进废纸篓(别的身份的空白草稿过不了检查)
    func saveAgent(id: String, draft: AgentProfileFile.Draft) throws(ConfigFileSaveError) {
        if draft.isBlank, AgentProfileStore.fileProblems(id: id, draft: draft).isEmpty {
            if agentFileIDs().contains(id) { try deleteAgentFile(id: id) }
            return
        }
        try ConfigFile.save({ try AgentProfileFile.fileData(draft) }, to: agentFileURL(id: id),
                            problems: { AgentProfileStore.fileProblems(id: id, in: $0) })
    }

    /// 删掉一个 agent 的配置文件:主 Agent、外部 agent 回到代码里那份,别的身份就没有了
    func deleteAgentFile(id: String) throws(ConfigFileSaveError) {
        try discard(agentFileURL(id: id), missing: "没有找到 \(id).json")
    }

    // MARK: - skill 文件

    /// 新建一个 skill 时名字能不能用(表单里边填边查与保存前共用,ADR-0038):写法照读的那一套的说法;文件或目录已经占了的不行
    func newSkillProblems(name: String) -> [String] {
        guard SkillLibrary.isValidName(name) else {
            return [name.isEmpty ? "要给它起个名字" : "skill 的名字要是\(SkillLibrary.nameRule)"]
        }
        let file = skillsDirectory.appendingPathComponent("\(name).md")
        let folder = skillsDirectory.appendingPathComponent(name, isDirectory: true)
        let taken = FileManager.default.fileExists(atPath: file.path) || FileManager.default.fileExists(atPath: folder.path)
        return taken ? ["已经有「\(name)」这个 skill 了"] : []
    }

    /// 新建一个 skill:`<name>.md`,带 front-matter 的骨架,正文是占位的话,要打开改成自己的做法。名字不能用就不写
    func createSkill(name: String) throws(ConfigFileSaveError) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let problems = newSkillProblems(name: name)
        guard problems.isEmpty else { throw .refused(problems) }
        let file = skillsDirectory.appendingPathComponent("\(name).md")
        try ConfigFile.save({ Data(Self.skeleton(name: name).utf8) }, to: file, problems: { data in
            // 骨架按读的那一套过一遍:读不回来就是这里写错了
            guard let text = String(data: data, encoding: .utf8),
                  case .success = SkillLibrary.parse(text, expectedName: name, file: file) else { return ["skill 文档读不回来"] }
            return []
        })
    }

    /// 删掉一个 skill 的文件:放在目录里的(`<name>/SKILL.md`)连目录一起
    func deleteSkill(_ skill: Skill) throws(ConfigFileSaveError) {
        let folder = skill.file.deletingLastPathComponent()
        let whole = folder.lastPathComponent == skill.name && skill.file.lastPathComponent == SkillLibrary.openStandardFile
        try discard(whole ? folder : skill.file, missing: "没有找到「\(skill.name)」的文件")
    }

    private static func skeleton(name: String) -> String {
        """
        ---
        name: \(name)
        description: 一句话说明什么时候用它
        ---

        要照做的做法。
        """
    }

    /// 移进废纸篓;文件已经不在了(别处删过)也说清
    private func discard(_ url: URL, missing: String) throws(ConfigFileSaveError) {
        guard FileManager.default.fileExists(atPath: url.path) else { throw .unwritable(missing) }
        do {
            try trash(url)
        } catch {
            throw .unwritable("移进废纸篓没成:\(error.localizedDescription)")
        }
    }
}
