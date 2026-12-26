import Foundation

/// 一个 skill(ADR-0016 第 3 条):一份 markdown 指令文档——front-matter 带 name 与 description,正文是要照做的做法。
/// skill 只是文字:可执行的能力不新造,交给 run_script
struct Skill: Equatable, Identifiable, Sendable {
    let name: String
    let description: String
    /// front-matter 之后的正文(去掉首尾空行)
    let body: String
    /// 从哪个文件读来的
    let file: URL
    var id: String { name }
}

/// 一个 skill 文件读不出的原因
struct SkillFileProblem: Error, Equatable {
    let reason: String
}

/// skill 库:`~/.vela/skills/`,用到时现扫一遍(文件很少,读得起;改了文件下一件任务就生效)。
///
/// 两种放法都认:目录里一个 `<name>.md`(决策记录写的写法),或 `<name>/SKILL.md`(Agent Skills 开放标准的写法,
/// agentskills.io/specification:别处下载的 skill 不用改就能放进来)。名字以 front-matter 的 name 为准,
/// 且必须与文件名 / 目录名一致——一个 skill 只有一个身份,agent 配置里按它引用。
/// 每个文件各查各的:坏的那个只报它自己,其余照用;名字不像 skill 的文件(README.md)、没有 SKILL.md 的目录不当 skill,也不报——
/// agent 引用了却没加载的,拼提示词时写明(SkillMount 另提示用户)。
///
/// 随应用自带的(`BuiltinSkills`)在 `load` 这一层合进来,各处取到的都有它;用户放了同名且读得出的,用他的
/// (与 agent 配置同名覆盖内建的一个规矩,坏了的照样用自带的并报出来)
enum SkillLibrary {
    /// 扫描结果
    struct Loaded: Equatable, Sendable {
        /// 按名字排好的全部 skill
        var skills: [Skill] = []
        /// 读不出的文件与原因(`文件名:原因`),按文件名排
        var problems: [String] = []
        /// 目录还不存在(= 一个 skill 都没有,不算问题)
        var directoryExists = true

        func skill(named name: String) -> Skill? { skills.first { $0.name == name } }

        /// 这一个 skill 的问题条目(文件叫 `<name>.md`,或目录 `<name>/`)
        func problem(for skillName: String) -> String? {
            problems.first { $0.hasPrefix("\(skillName):") || $0.hasPrefix("\(skillName).md:") || $0.hasPrefix("\(skillName)/:") }
        }
    }

    /// 一个 skill 文件的大小上限:正文每次开工都进系统提示词,放不下这么大的
    static let maxFileBytes = 64 * 1024
    /// 开放标准给 description 的上限
    static let maxDescriptionLength = 1_024
    static let openStandardFile = "SKILL.md"

    /// 能用的全部:目录里的文件加自带的
    static func load(from directory: URL, fileManager: FileManager = .default) -> Loaded {
        var loaded = loadFiles(from: directory, fileManager: fileManager)
        let added = BuiltinSkills.all.filter { loaded.skill(named: $0.name) == nil }
        loaded.skills = (loaded.skills + added).sorted { $0.name < $1.name }
        return loaded
    }

    /// 只有目录里的文件:给管文件的地方用(设置页的清单、重新加载的摘要)
    static func loadFiles(from directory: URL, fileManager: FileManager = .default) -> Loaded {
        var loaded = Loaded()
        guard let entries = try? fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isDirectoryKey],
                                                                 options: [.skipsHiddenFiles]) else {
            if fileManager.fileExists(atPath: directory.path) { loaded.problems.append("skill 目录读不出:\(directory.path)") }
            loaded.directoryExists = false
            return loaded
        }
        var seen = Set<String>()
        for entry in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let entryName = entry.lastPathComponent
            let file: URL
            let expected: String
            let label: String
            if (try? entry.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
                expected = entryName
                file = entry.appendingPathComponent(openStandardFile)
                label = "\(entryName)/"
                // 没有 SKILL.md 的目录不当 skill(从别处克隆下来的仓库常带着 scripts 之类的目录)
                guard fileManager.fileExists(atPath: file.path) else { continue }
                guard isValidName(expected) else {
                    loaded.problems.append("\(label):目录名不是合法的 skill 名(\(nameRule))")
                    continue
                }
            } else if entryName.lowercased().hasSuffix(".md") {
                // 名字不像 skill 的 markdown(README.md、LICENSE.md)不当 skill
                expected = String(entryName.dropLast(3))
                guard isValidName(expected) else { continue }
                file = entry
                label = entryName
            } else {
                continue // 别的文件不管
            }
            guard seen.insert(expected).inserted else {
                loaded.problems.append("\(label):与另一个 \(expected) 重名,只用了先读到的那个")
                continue
            }
            switch read(file) {
            case .failure(let problem): loaded.problems.append("\(label):\(problem.reason)")
            case .success(let text):
                switch parse(text, expectedName: expected, file: file) {
                case .failure(let problem): loaded.problems.append("\(label):\(problem.reason)")
                case .success(let skill): loaded.skills.append(skill)
                }
            }
        }
        return loaded
    }

    /// skill 名字的写法(照开放标准):1–64 个小写字母、数字或连字符,不以连字符开头或结尾,不含连续连字符
    static func isValidName(_ name: String) -> Bool {
        guard (1...64).contains(name.unicodeScalars.count), let first = name.first, let last = name.last,
              first != "-", last != "-", !name.contains("--") else { return false }
        return name.unicodeScalars.allSatisfy { ("a"..."z").contains($0) || ("0"..."9").contains($0) || $0 == "-" }
    }

    static let nameRule = "1–64 个小写字母、数字或连字符,不以连字符开头或结尾"

    /// 一份 skill 文档 → skill。`expectedName` 是文件名(不含 .md)或所在目录名,front-matter 的 name 要与它一致
    static func parse(_ text: String, expectedName: String, file: URL) -> Result<Skill, SkillFileProblem> {
        // 换行先归成 \n:CRLF 在 Swift 里是一个字符,按 \n 切不开
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        var lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        if lines.first?.hasPrefix("\u{FEFF}") == true { lines[0].removeFirst() } // 带 BOM 的文件
        guard let open = lines.firstIndex(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }),
              isDelimiter(lines[open]) else {
            return .failure(SkillFileProblem(reason: "开头不是 front-matter(第一行要是 ---)"))
        }
        // 收尾的 --- 要顶格:多行值里缩进的 --- 是值的一部分
        guard let close = lines[(open + 1)...].firstIndex(where: isDelimiter) else {
            return .failure(SkillFileProblem(reason: "front-matter 没有收尾的 ---"))
        }
        let fields = frontMatter(lines[(open + 1)..<close])
        guard let name = fields["name"], !name.isEmpty else { return .failure(SkillFileProblem(reason: "front-matter 里没有 name")) }
        guard name == expectedName else { return .failure(SkillFileProblem(reason: "front-matter 的 name「\(name)」与文件名(或目录名)「\(expectedName)」不一致")) }
        guard let description = fields["description"], !description.isEmpty else { return .failure(SkillFileProblem(reason: "front-matter 里没有 description")) }
        guard description.count <= maxDescriptionLength else {
            return .failure(SkillFileProblem(reason: "description 超过 \(maxDescriptionLength) 字(开放标准的上限)"))
        }
        let body = lines[(close + 1)...].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else { return .failure(SkillFileProblem(reason: "front-matter 之后没有正文")) }
        return .success(Skill(name: name, description: description, body: body, file: file))
    }

    /// front-matter 的各字段(顶层 `key: value`):值两边的成对引号去掉;`|`、`>` 起头的多行值并成一段;
    /// 缩进的行是上一个字段的嵌套内容(metadata 这类),跳过。认不得的字段也跳过:开放标准允许各家加自己的字段
    private static func frontMatter(_ lines: ArraySlice<String>) -> [String: String] {
        var fields: [String: String] = [:]
        var index = lines.startIndex
        while index < lines.endIndex {
            let line = lines[index]
            index += 1
            guard let colon = line.firstIndex(of: ":"), !line.hasPrefix(" "), !line.hasPrefix("\t"),
                  !line.allSatisfy({ $0 == " " || $0 == "\t" }) else { continue }
            let key = String(line[..<colon]).trimmingCharacters(in: .whitespaces)
            let raw = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            guard !key.isEmpty else { continue }
            if raw.hasPrefix("|") || raw.hasPrefix(">") {
                var block: [String] = []
                while index < lines.endIndex {
                    let next = lines[index]
                    let blank = next.trimmingCharacters(in: .whitespaces).isEmpty
                    guard blank || next.hasPrefix(" ") || next.hasPrefix("\t") else { break }
                    block.append(next.trimmingCharacters(in: .whitespaces))
                    index += 1
                }
                while block.last?.isEmpty == true { block.removeLast() }
                if raw.hasPrefix("|") {
                    fields[key] = block.joined(separator: "\n")
                } else {
                    // 折叠:同一段里的行用空格接起来,空行分段
                    var folded = ""
                    var blank = false
                    for line in block {
                        if line.isEmpty { blank = true; continue }
                        if !folded.isEmpty { folded += blank ? "\n" : " " }
                        folded += line
                        blank = false
                    }
                    fields[key] = folded
                }
            } else {
                fields[key] = singleLineValue(raw)
            }
        }
        return fields
    }

    /// front-matter 的分隔符 `---`:顶格,后面最多跟空白
    private static func isDelimiter(_ line: String) -> Bool {
        line.trimmingCharacters(in: .whitespaces) == "---" && !line.hasPrefix(" ") && !line.hasPrefix("\t")
    }

    /// 单行值:带引号的到配对的引号为止(引号里的 # 不算注释,引号后面的注释不要);
    /// 不带引号的去掉行尾注释(` #` 起头)
    private static func singleLineValue(_ raw: String) -> String {
        func plain(_ text: String) -> String {
            var value = text
            if let mark = value.range(of: " #") ?? value.range(of: "\t#") { value = String(value[..<mark.lowerBound]) }
            return value.trimmingCharacters(in: .whitespaces)
        }
        guard let first = raw.first, first == "\"" || first == "'" else { return plain(raw) }
        func after(_ index: String.Index) -> String.Index? { raw.index(index, offsetBy: 1, limitedBy: raw.endIndex) }
        var index = raw.index(after: raw.startIndex)
        while index < raw.endIndex {
            let character = raw[index]
            if first == "\"", character == "\\" {
                guard let skipped = after(index), let next = after(skipped) else { break }
                index = next
            } else if character == first {
                if let doubled = after(index), first == "'", doubled < raw.endIndex, raw[doubled] == first {
                    // 单引号里两个单引号是一个单引号
                    guard let next = after(doubled) else { break }
                    index = next
                } else {
                    return unquote(String(raw[...index]))
                }
            } else {
                guard let next = after(index) else { break }
                index = next
            }
        }
        // 引号没配上:当不带引号的值处理,那个引号留着——出现在 name 上时会与文件名对不上,照样报出来
        return plain(raw)
    }

    private static func unquote(_ value: String) -> String {
        if value.count >= 2, value.hasPrefix("\""), value.hasSuffix("\"") {
            let inner = value.dropFirst().dropLast()
            return inner.replacingOccurrences(of: #"\\""#, with: "\"").replacingOccurrences(of: #"\\\\"#, with: "\\")
        }
        if value.count >= 2, value.hasPrefix("'"), value.hasSuffix("'") {
            return value.dropFirst().dropLast().replacingOccurrences(of: "''", with: "'")
        }
        return value
    }

    private static func read(_ file: URL) -> Result<String, SkillFileProblem> {
        // 不是普通文件的不读:管道会一直等,把启动和重新加载卡住
        let data: Data
        switch RegularFile.read(file, maxBytes: maxFileBytes) {
        case .success(let read)?: data = read
        case .failure(.tooLarge)?: return .failure(SkillFileProblem(reason: "文件超过 \(maxFileBytes / 1024) KiB"))
        default: return .failure(SkillFileProblem(reason: "读不出文件"))
        }
        guard let text = String(data: data, encoding: .utf8) else { return .failure(SkillFileProblem(reason: "不是 UTF-8 文本")) }
        return .success(text)
    }

    /// 给一件 agent 的系统提示词接的那一段(ADR-0016 第 3 条):按它引用的顺序列出 skill 的说明与正文。
    /// 引用了却不在库里、或文件有问题的,末尾写明——模型才知道这条约定没法照做,在结论里说清楚。
    /// 一个 skill 都没有(也没引用)返回空串,系统提示词原样
    static func promptSection(named names: [String], from loaded: Loaded) -> String {
        // 引用重复的只列一次
        let names = names.reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
        let found = names.compactMap(loaded.skill(named:))
        let missing = names.filter { loaded.skill(named: $0) == nil }
        guard !found.isEmpty || !missing.isEmpty else { return "" }
        var lines = ["", "以下是这次任务要照做的 skill:写好的做法、流程与约定,按它做;与任务说明冲突时,以任务说明为准。", ""]
        for skill in found {
            lines += ["## skill:\(skill.name)", skill.description, "", skill.body, ""]
        }
        if !missing.isEmpty {
            let reasons = missing.map { loaded.problem(for: $0) ?? "\($0):目录里没有" }
            let listed = reasons.joined(separator: ";")
            lines += ["没加载成的 skill(\(listed))。",
                      "这些约定这次没法照做:做不到的部分在结论里写明,不要假装照做了。", ""]
        }
        return lines.joined(separator: "\n")
    }
}
