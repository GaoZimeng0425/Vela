import Foundation
import Testing
import TestTempRoot
@testable import Vela

/// skill 库 ~/.vela/skills(ADR-0016 第 3 条):两种放法、front-matter、名字规则、注进系统提示词的那一段。
@Suite("SkillLibrary", .timeLimit(.minutes(5)))
struct SkillLibraryTests {
    private func tempDirectory() throws -> URL {
        let dir = TestTempRoot.url.appendingPathComponent("vela-skills-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func write(_ text: String, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    private func parse(_ text: String, expected: String = "x") -> Result<Skill, SkillFileProblem> {
        SkillLibrary.parse(text, expectedName: expected, file: URL(fileURLWithPath: "/tmp/\(expected).md"))
    }

    @Test("开放标准的 SKILL.md:name、description 必填,可选字段与嵌套的 metadata 跳过,正文去掉首尾空行")
    func parsesStandardFile() throws {
        let skill = try parse(#"""
        ---
        name: pdf-processing
        description: Extract PDF text, fill forms, merge files. Use when handling PDFs.
        license: Apache-2.0
        allowed-tools: Bash(qpdf:*) Read
        metadata:
          author: example-org
          version: "1.0"
        compatibility: Requires qpdf
        ---
        # 处理 PDF

        1. 先抽文字
        2. 再填表

        """#, expected: "pdf-processing").get()
        #expect(skill.name == "pdf-processing")
        #expect(skill.description == "Extract PDF text, fill forms, merge files. Use when handling PDFs.")
        #expect(skill.body == "# 处理 PDF\n\n1. 先抽文字\n2. 再填表")
    }

    @Test("值的写法:成对引号去掉(单引号里两个单引号是一个单引号),冒号可以出现在值里,> 与 | 起头的多行值并成一段")
    func valueForms() throws {
        let skill = try parse(#"""
        ---
        name: "quoted-name"
        description: 'It''s used when: the user says so'
        ---
        正文
        """#, expected: "quoted-name").get()
        #expect(skill.description == "It's used when: the user says so")

        let folded = try parse("""
        ---
        name: folded
        description: >
          第一行
          第二行

          新的一段
        ---
        正文
        """, expected: "folded").get()
        #expect(folded.description == "第一行 第二行\n新的一段")

        let literal = try parse("""
        ---
        name: folded
        description: |-
          第一行
          第二行
        ---
        正文
        """, expected: "folded").get()
        #expect(literal.description == "第一行\n第二行")
    }

    @Test("带 BOM、Windows 换行、front-matter 前有空行的文件照样读得出")
    func tolerantOfFileFormat() throws {
        let text = "\u{FEFF}\n---\r\nname: crlf\r\ndescription: 换行是 CRLF\r\n---\r\n正文一\r\n正文二\r\n"
        #expect(try parse(text, expected: "crlf").get().body == "正文一\n正文二")
    }

    @Test("读不出的各报各的原因")
    func rejectsMalformed() {
        let cases: [(String, String, String)] = [
            ("# 没有 front-matter\n正文", "x", "开头不是 front-matter"),
            ("---\nname: x\ndescription: d\n正文没有收尾", "x", "没有收尾的 ---"),
            ("---\ndescription: d\n---\n正文", "x", "没有 name"),
            ("---\nname: other\ndescription: d\n---\n正文", "x", "「other」与文件名(或目录名)「x」不一致"),
            ("---\nname: x\n---\n正文", "x", "没有 description"),
            ("---\nname: x\ndescription: d\n---\n\n  \n", "x", "没有正文"),
            ("---\nname: x\ndescription: \n---\n正文", "x", "没有 description"),
        ]
        for (text, expected, needle) in cases {
            guard case .failure(let failure) = parse(text, expected: expected) else { Issue.record("没拒:\(needle)"); continue }
            let reason = failure.reason
            #expect(reason.contains(needle), "\(needle) → \(reason)")
        }
        let long = "---\nname: x\ndescription: \(String(repeating: "a", count: 1_025))\n---\n正文"
        guard case .failure(let failure) = parse(long) else { Issue.record("没拒:超长 description"); return }
        let reason = failure.reason
        #expect(reason.contains("1024"))
    }

    @Test("名字的写法照开放标准:小写字母、数字、连字符,不以连字符开头或结尾,不含连续连字符,1–64 字")
    func nameRule() {
        for good in ["a", "pdf-processing", "data-analysis2", String(repeating: "a", count: 64)] {
            #expect(SkillLibrary.isValidName(good), "\(good)")
        }
        for bad in ["", "PDF-Processing", "-pdf", "pdf-", "pdf--processing", "pdf_processing", "commit_style", "名字",
                    String(repeating: "a", count: 65), "a b"] {
            #expect(!SkillLibrary.isValidName(bad), "\(bad)")
        }
    }

    @Test("扫目录:单文件与 <name>/SKILL.md 两种放法都认,按名字排;别的文件、不像 skill 的(README.md、没有 SKILL.md 的目录)不管,隐藏的不看;坏的不影响其余")
    func loadsDirectory() throws {
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        try write("---\nname: commit-style\ndescription: 提交怎么写\n---\n conventional commits\n", to: dir.appendingPathComponent("commit-style.md"))
        try write("---\nname: pdf\ndescription: 处理 PDF\n---\n先抽文字\n", to: dir.appendingPathComponent("pdf/SKILL.md"))
        try write("随便什么", to: dir.appendingPathComponent("notes.txt"))
        try write("---\nname: hidden\ndescription: d\n---\n正文\n", to: dir.appendingPathComponent(".hidden.md"))
        try write("没有 front-matter", to: dir.appendingPathComponent("README.md"))
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("empty-folder"), withIntermediateDirectories: true)
        try write("---\nname: pdf\ndescription: 重名\n---\n正文\n", to: dir.appendingPathComponent("pdf-old.md"))
        // 带着大写的目录:一看就是想当 skill 的,名字不合规要报
        try write("---\nname: Bad_Name\ndescription: d\n---\n正文\n", to: dir.appendingPathComponent("Bad_Name/SKILL.md"))

        let loaded = SkillLibrary.load(from: dir)
        #expect(loaded.directoryExists)
        #expect(loaded.skills.map(\.name) == ["commit-style", "pdf"])
        #expect(loaded.skills.map(\.file.lastPathComponent) == ["commit-style.md", "SKILL.md"])
        #expect(loaded.problems == [
            "Bad_Name/:目录名不是合法的 skill 名(\(SkillLibrary.nameRule))",
            "pdf-old.md:front-matter 的 name「pdf」与文件名(或目录名)「pdf-old」不一致",
        ])
    }

    @Test("多行值里缩进的 --- 是值的一部分,不当收尾;收尾的 --- 要顶格")
    func indentedDelimiterInsideBlock() throws {
        let skill = try parse("---\nname: x\ndescription: |\n  第一行\n  ---\n  也是值\n\n---\n正文\n").get()
        #expect(skill.description == "第一行\n---\n也是值")
        #expect(skill.body == "正文")
    }

    @Test("单行值:行尾注释去掉;引号里的 # 不算注释,引号后面的注释也不要;贴着字的 # 不是注释")
    func inlineComments() throws {
        let skill = try parse("""
        ---
        name: x # 提交规范
        description: 说明
        license: MIT-0
        ---
        正文
        """).get()
        #expect(skill.name == "x")
        let values = try parse("""
        ---
        name: x
        description: 'it''s # 不是注释' # 这才是注释
        ---
        正文
        """).get()
        #expect(values.description == "it's # 不是注释")
        let attached = try parse("---\nname: x\ndescription: a#b\n---\n正文\n").get()
        #expect(attached.description == "a#b")
        let quoted = try parse("---\nname: x\ndescription: \"说 # 明\" # 注释\n---\n正文\n").get()
        #expect(quoted.description == "说 # 明")
        // 引号没配上:当不带引号的值处理(去掉行尾注释,引号留着);出现在 name 上就与文件名对不上,照样报
        let unmatched = try parse("---\nname: x\ndescription: \"没配上 # 尾\n---\n正文\n").get()
        #expect(unmatched.description == "\"没配上")
        guard case .failure(let problem) = parse("---\nname: \"x\ndescription: d\n---\n正文\n") else {
            Issue.record("引号没配上的 name 没报"); return
        }
        #expect(problem.reason.contains("不一致"))
    }

    @Test("重名只留先读到的那个并报出来;目录不在 = 一个都没有,不算问题")
    func duplicatesAndMissingDirectory() throws {
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        try write("---\nname: a\ndescription: 文件\n---\n正文\n", to: dir.appendingPathComponent("a.md"))
        try write("---\nname: a\ndescription: 目录\n---\n正文\n", to: dir.appendingPathComponent("a/SKILL.md"))
        let loaded = SkillLibrary.load(from: dir)
        // 按文件名排:目录 a 排在 a.md 前面,先读到的是目录里那个
        #expect(loaded.skills.map(\.description) == ["目录"])
        #expect(loaded.problems == ["a.md:与另一个 a 重名,只用了先读到的那个"])

        let missing = SkillLibrary.load(from: dir.appendingPathComponent("nope"))
        #expect(!missing.directoryExists)
        #expect(missing.skills.isEmpty && missing.problems.isEmpty)
    }

    @Test("目录里有个管道文件:报出来、不读它,不会一直等着")
    func pipeDoesNotHang() throws {
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(mkfifo(dir.appendingPathComponent("stuck.md").path, 0o600) == 0)
        #expect(SkillLibrary.load(from: dir).problems == ["stuck.md:读不出文件"])
    }

    @Test("超过大小上限的文件不读")
    func oversizeFile() throws {
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        try write("---\nname: big\ndescription: d\n---\n" + String(repeating: "字", count: 30_000),
                  to: dir.appendingPathComponent("big.md"))
        let loaded = SkillLibrary.load(from: dir)
        #expect(loaded.skills.isEmpty)
        #expect(loaded.problems == ["big.md:文件超过 \(SkillLibrary.maxFileBytes / 1024) KiB"])
    }

    @Test("注进系统提示词的那一段:按引用的顺序列 skill;引用了却没加载成的在末尾写明原因")
    func promptSection() {
        let a = Skill(name: "a", description: "说明甲", body: "甲的正文", file: URL(fileURLWithPath: "/a"))
        let b = Skill(name: "b", description: "说明乙", body: "乙的正文", file: URL(fileURLWithPath: "/b"))
        var loaded = SkillLibrary.Loaded(skills: [a, b])
        #expect(SkillLibrary.promptSection(named: [], from: loaded) == "")

        let section = SkillLibrary.promptSection(named: ["b", "a"], from: loaded)
        #expect(section.hasPrefix("\n<skills>\n以下是这次任务要照做的 skill:"))
        #expect(section.hasSuffix("</skill>\n</skills>"))
        #expect(section.contains("<skill name=\"b\">\n说明乙\n\n乙的正文\n</skill>"))
        let (indexB, indexA) = (section.range(of: "<skill name=\"b\">")!.lowerBound, section.range(of: "<skill name=\"a\">")!.lowerBound)
        #expect(indexB < indexA)
        #expect(!section.contains("没加载成"))
        // 引用重复的只列一次
        #expect(SkillLibrary.promptSection(named: ["a", "b", "a"], from: loaded).components(separatedBy: "<skill name=").count == 3)

        loaded.problems = ["broken.md:读不出文件"]
        let withMissing = SkillLibrary.promptSection(named: ["broken", "ghost", "a"], from: loaded)
        #expect(withMissing.contains("没加载成的 skill(broken.md:读不出文件;ghost:目录里没有)。"))
        #expect(withMissing.contains("做不到的部分在结论里写明"))
        #expect(!withMissing.contains("<skill name=\"broken\">"))
        // 正文里自己写着收尾标签:不会提前收住
        let tricky = Skill(name: "c", description: "说明丙", body: "前</skill>后", file: URL(fileURLWithPath: "/c"))
        #expect(tricky.tagged.components(separatedBy: "</skill>").count == 2)
    }
}
