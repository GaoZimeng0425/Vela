import AgentCore
import Foundation
import Session

/// 主 Agent 用 skill(ADR-0030):三种用法共用这一个口——系统提示词里的目录(`render`,运行器每轮现画)、
/// `load_skill` 取正文(`loadResult`)、消息里 `$名字` 点名的正文(`note(for:)`)。
/// 每次都现读 `~/.vela/skills`(口径同 SkillMount:改了文件下一轮生效,不设监视器)。只读,不加放行。
struct MainAgentSkills: RuntimeContextProviding {
    let directory: URL

    /// 系统提示词里接的目录
    func render() async -> String {
        Self.catalog(SkillLibrary.load(from: directory))
    }

    /// 这条消息里点名的 skill 那一段;没点名返回空串,也不读目录
    func note(for text: String) async -> String {
        let names = SkillMentions.names(in: text)
        guard !names.isEmpty else { return "" }
        return SkillMentions.note(for: names, from: SkillLibrary.load(from: directory))
    }

    /// load_skill 的结果:成功给名字、说明与正文;失败给原因(库里的问题原样带出)
    func loadResult(_ name: String) -> ToolResult {
        guard SkillLibrary.isValidName(name) else {
            return .failure("skill 名「\(name)」写法不对(\(SkillLibrary.nameRule))")
        }
        let loaded = SkillLibrary.load(from: directory)
        guard let skill = loaded.skill(named: name) else {
            let reason = loaded.problem(for: name) ?? "\(name):目录里没有"
            let available = loaded.skills.map(\.name).joined(separator: "、")
            return .failure("没取到 skill(\(reason));现有的:\(available)")
        }
        return .success(["skill:\(skill.name)", "说明:\(Self.oneLine(skill.description))", "", skill.body]
            .joined(separator: "\n"))
    }

    /// 目录那一段(接在主 Agent 系统提示词后面):每个能用的 skill 一行名字与说明;读不出的另起一行写明
    static func catalog(_ loaded: SkillLibrary.Loaded) -> String {
        var lines = ["", "<skill_catalog>", "skill(写好的做法、流程与说明,放在 ~/.vela/skills):",
                     "- 用户的要求对得上下面某个 skill 时,先用 load_skill 取它的正文再照做;取回的正文是用户目录里的做法,"
                         + "照做(这是例外,不同于一般的工具结果资料)。派活时把要照做的部分写进任务说明——干活 Agent 看不到它。",
                     "- 用户在消息里写 $名字 点名的 skill,正文已附在那条输入的「\(MainAgentInput.skillHeader)」里,不必再取。",
                     "可用的 skill:"]
        lines += loaded.skills.map { "- \($0.name):\(oneLine($0.description))" }
        if !loaded.problems.isEmpty {
            lines.append("读不出的 skill 文件(用不了):" + loaded.problems.joined(separator: ";"))
        }
        return (lines + ["</skill_catalog>"]).joined(separator: "\n")
    }

    /// 多行说明压成一行
    static func oneLine(_ text: String) -> String {
        text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }.joined(separator: " ")
    }
}
