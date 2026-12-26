import Foundation
import Testing
import TestTempRoot
@testable import AgentCore
@testable import Session
@testable import TaskBoard
@testable import Vela

/// 主 Agent 用 skill(ADR-0030):消息里 \$名字 的识别、附进输入的那一段、系统提示词里的目录、load_skill。
@Suite("SkillMentions", .timeLimit(.minutes(1)))
struct SkillMentionsTests {
    private func tempDirectory() throws -> URL {
        let dir = TestTempRoot.url.appendingPathComponent("vela-main-skills-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func write(_ text: String, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    private func skillFile(_ name: String, _ description: String, _ body: String) -> String {
        "---\nname: \(name)\ndescription: \(description)\n---\n\(body)\n"
    }

    /// 一个库:weekly(好的)、broken(坏的:没有 description)
    private func library() throws -> URL {
        let dir = try tempDirectory()
        try write(skillFile("weekly", "写周报的格式", "按三段写:做了什么、卡在哪、下周做什么"), to: dir.appendingPathComponent("weekly.md"))
        try write("---\nname: broken\n---\n正文\n", to: dir.appendingPathComponent("broken.md"))
        return dir
    }

    // MARK: - 识别

    @Test("四种触发字符都认:半角 $、全角 ＄、¥、￥")
    func triggerCharacters() {
        #expect(SkillMentions.names(in: "$weekly") == ["weekly"])
        #expect(SkillMentions.names(in: "＄weekly") == ["weekly"])
        #expect(SkillMentions.names(in: "¥weekly") == ["weekly"])
        #expect(SkillMentions.names(in: "￥weekly") == ["weekly"])
    }

    @Test("位置:行首、空白之后、换行之后、全角空格之后都算;紧跟在别的字后面(邮箱、a$b)不算")
    func positions() {
        #expect(SkillMentions.names(in: "用 $weekly 写") == ["weekly"])
        #expect(SkillMentions.names(in: "第一行\n$weekly") == ["weekly"])
        #expect(SkillMentions.names(in: "写\t$a-b") == ["a-b"])
        #expect(SkillMentions.names(in: "写\u{3000}$weekly") == ["weekly"])
        #expect(SkillMentions.names(in: "a$b") == [])
        #expect(SkillMentions.names(in: "me$weekly@x.com") == [])
        #expect(SkillMentions.names(in: "用$weekly写") == [])
    }

    @Test("名字到第一个非名字字符为止:后跟中文、标点照认,跟大写字母、下划线不认;名字要合法(不以连字符起止)")
    func nameBoundaries() {
        #expect(SkillMentions.names(in: "$weekly,好吗") == ["weekly"])
        #expect(SkillMentions.names(in: "$weekly,帮我") == ["weekly"])
        #expect(SkillMentions.names(in: "$weekly写周报") == ["weekly"])
        #expect(SkillMentions.names(in: "$weekly。") == ["weekly"])
        #expect(SkillMentions.names(in: "$weeklyX") == [])
        #expect(SkillMentions.names(in: "$a_b") == [])
        #expect(SkillMentions.names(in: "$Weekly") == [])
        #expect(SkillMentions.names(in: "$weekly-") == [])
        #expect(SkillMentions.names(in: "$-weekly") == [])
        #expect(SkillMentions.names(in: "$a--b") == [])
        #expect(SkillMentions.names(in: "$ weekly") == [])
        #expect(SkillMentions.names(in: "$") == [])
        #expect(SkillMentions.names(in: "$$weekly") == [])
        #expect(SkillMentions.names(in: "$weekly\n") == ["weekly"])
    }

    @Test("纯数字的 $100、$5 是金额,不算点名;数字夹字母的照常算")
    func numericIsNotMention() {
        #expect(SkillMentions.names(in: "花了 $100 买书") == [])
        #expect(SkillMentions.names(in: "$5") == [])
        #expect(SkillMentions.names(in: "￥200 $v2 $2-step") == ["v2", "2-step"])
    }

    @Test("同一条消息重复点名只算一次,按先后")
    func duplicates() {
        #expect(SkillMentions.names(in: "$b $a $b ¥a") == ["b", "a"])
    }

    // MARK: - 附进输入的那一段

    @Test("点名存在的:附正文;不存在的:写明没找到与原因;坏文件:带出问题;一个都没点名:空")
    func noteSection() throws {
        let loaded = SkillLibrary.load(from: try library())
        let note = SkillMentions.note(for: ["weekly", "nope", "broken"], from: loaded)
        #expect(note.hasPrefix(MainAgentInput.skillHeader))
        #expect(note.contains("## skill:weekly"))
        #expect(note.contains("写周报的格式"))
        #expect(note.contains("按三段写"))
        #expect(note.contains("nope:目录里没有"))
        #expect(note.contains("broken.md:front-matter 里没有 description"))
        #expect(note.contains("不必再用 load_skill"))
        #expect(SkillMentions.note(for: [], from: loaded).isEmpty)
        // 只有没找到的:不提正文已附上
        let missing = SkillMentions.note(for: ["nope"], from: loaded)
        #expect(!missing.contains("## skill:"))
        #expect(missing.contains("nope:目录里没有"))
    }

    // MARK: - 系统提示词里的目录

    @Test("目录:每个能用的 skill 一行名字与说明(多行说明压成一行),说明用 load_skill;读不出的写明")
    func catalog() throws {
        let dir = try library()
        try write("---\nname: multi\ndescription: |\n  第一行\n  第二行\n---\n正文\n", to: dir.appendingPathComponent("multi.md"))
        let text = MainAgentSkills.catalog(SkillLibrary.load(from: dir))
        #expect(text.contains("- weekly:写周报的格式"))
        #expect(text.contains("- multi:第一行 第二行"))
        #expect(text.contains("load_skill"))
        #expect(text.contains("broken.md"))
        #expect(!text.contains("按三段写")) // 只列目录,正文不进系统提示词
    }

    @Test("用户一个 skill 都没有(目录不存在、只有坏文件):目录里仍列着自带的")
    func builtinOnlyCatalog() throws {
        let missing = TestTempRoot.url.appendingPathComponent("vela-none-\(UUID().uuidString)")
        #expect(MainAgentSkills.catalog(SkillLibrary.load(from: missing)).contains("- vela-help:"))
        let dir = try tempDirectory()
        try write("---\nname: broken\n---\n正文\n", to: dir.appendingPathComponent("broken.md"))
        let text = MainAgentSkills.catalog(SkillLibrary.load(from: dir))
        #expect(text.contains("- vela-help:"))
        #expect(text.contains("broken.md"))
    }

    @Test("现读:改了文件,下一次取目录就变")
    func catalogRereads() async throws {
        let dir = try library()
        let skills = MainAgentSkills(directory: dir)
        #expect(!(await skills.render()).contains("- added"))
        try write(skillFile("added", "新加的", "正文"), to: dir.appendingPathComponent("added/SKILL.md"))
        #expect(await skills.render().contains("- added:新加的"))
    }

    @Test("消息里点名:读目录拼那一段;没点名不读目录")
    func noteFromText() async throws {
        let skills = MainAgentSkills(directory: try library())
        #expect(await skills.note(for: "$weekly 写一下").contains("按三段写"))
        #expect(await skills.note(for: "写一下 a$weekly").isEmpty)
        let gone = MainAgentSkills(directory: URL(fileURLWithPath: "/nonexistent-\(UUID().uuidString)"))
        #expect(await gone.note(for: "$weekly").contains("weekly:目录里没有"))
    }

    // MARK: - load_skill

    @MainActor
    private func tools(_ dir: URL?) -> MainAgentTools {
        MainAgentTools(kinds: [(id: "desktop", summary: "操作电脑")], board: TaskLedger(), port: nil,
                       skills: dir.map(MainAgentSkills.init(directory:)))
    }

    @Test("load_skill:接了 skill 库才有这个工具;返回名字、说明与正文")
    @MainActor
    func loadSkill() async throws {
        #expect(!tools(nil).specs.map(\.name).contains(MainAgentTools.loadSkillToolName))
        let main = tools(try library())
        #expect(main.specs.map(\.name).last == MainAgentTools.loadSkillToolName)
        let result = try await main.execute(ToolCall(id: "c", name: "load_skill", args: ["name": "weekly"]))
        #expect(result.ok)
        #expect(result.detail.contains("skill:weekly"))
        #expect(result.detail.contains("写周报的格式"))
        #expect(result.detail.contains("按三段写"))
    }

    @Test("load_skill:不存在、文件坏了、名字写法不对、没给名字,都回清楚的错误")
    @MainActor
    func loadSkillFailures() async throws {
        let main = tools(try library())
        func run(_ args: [String: String]) async throws -> ToolResult {
            try await main.execute(ToolCall(id: "c", name: "load_skill", args: args))
        }
        let missing = try await run(["name": "nope"])
        #expect(!missing.ok && missing.detail.contains("nope:目录里没有") && missing.detail.contains("weekly"))
        let broken = try await run(["name": "broken"])
        #expect(!broken.ok && broken.detail.contains("没有 description"))
        let bad = try await run(["name": "Weekly!"])
        #expect(!bad.ok && bad.detail.contains("写法不对"))
        let none = try await run([:])
        #expect(!none.ok && none.detail.contains("缺 name"))
    }
}
