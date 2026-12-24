import Foundation

/// 记忆在盘上的写法(ADR-0024 4.9 第 4 条):纯 Markdown,人能直接打开看、改、删。
///
/// 任务档案按月追加成一个文件,一节一条;节标题 `## <任务号> · <时刻> · <类型>`,之后每行一个字段。
/// 字段值里的换行写成续行(行首两个空格),所以正文里的文字永远不会顶格冒出一个 `## ` 把档案切错。
/// 检查点、笔记一条一个文件:首行标题,接着几行字段,一个空行之后是正文原样。
enum MemoryMarkdown {
    // MARK: - 时刻

    /// 字段里的时刻:本地时区、带偏移,读回来与写下的同一秒
    static func timestamp(_ date: Date) -> String {
        formatter("yyyy-MM-dd HH:mm:ss Z").string(from: date)
    }

    static func parseTimestamp(_ text: String) -> Date? {
        formatter("yyyy-MM-dd HH:mm:ss Z").date(from: text.trimmingCharacters(in: .whitespaces))
    }

    /// 标题里的时刻(到分钟)
    static func minute(_ date: Date) -> String {
        formatter("yyyy-MM-dd HH:mm").string(from: date)
    }

    /// 目录与候选清单里的日期
    static func day(_ date: Date) -> String {
        formatter("yyyy-MM-dd").string(from: date)
    }

    /// 任务档案的月份文件名
    static func month(_ date: Date) -> String {
        formatter("yyyy-MM").string(from: date)
    }

    private static func formatter(_ format: String) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = format
        return formatter
    }

    // MARK: - 字段

    /// 「键:值」一行;值里的换行写成续行(行首两个空格)
    static func field(_ key: String, _ value: String) -> String {
        let lines = normalizingNewlines(value).split(separator: "\n", omittingEmptySubsequences: false)
        return ([key + ":" + (lines.first.map(String.init) ?? "")] + lines.dropFirst().map { "  " + $0 }).joined(separator: "\n")
    }

    /// 读入先归一换行(CRLF、CR → LF):用户在别的编辑器里改过、存成 Windows 换行,也照样读
    static func normalizingNewlines(_ text: String) -> String {
        // "\r\n" 在 Swift 里是一个字符,按字符查 "\r" 查不到,按字节查
        guard text.utf8.contains(UInt8(ascii: "\r")) else { return text }
        return text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
    }

    /// 把一段字段行读成 [键: 值](续行拼回换行);认不出的行跳过。键按出现先后,同键取第一次。
    /// 值里的空行写下来是只有两个空格的续行;编辑器去掉行尾空白后它成了真空行——空行之后仍以两空格开头的照旧算续行
    static func fields(_ lines: [Substring]) -> [String: String] {
        var result: [String: String] = [:]
        var current: (key: String, value: String)?
        var blanks = 0
        func flush() {
            if let current, result[current.key] == nil { result[current.key] = current.value }
            current = nil
            blanks = 0
        }
        for line in lines {
            if line.hasPrefix("  "), current != nil {
                current?.value += String(repeating: "\n", count: blanks + 1) + line.dropFirst(2)
                blanks = 0
                continue
            }
            if line.isEmpty, current != nil {
                blanks += 1
                continue
            }
            flush()
            guard let colon = line.firstIndex(of: ":") else { continue }
            current = (String(line[..<colon]), String(line[line.index(after: colon)...]))
        }
        flush()
        return result
    }

    /// 一行写法:换行压成空格(步骤、一行说明用)
    static func flat(_ text: String) -> String {
        String(text.map { $0.isNewline ? " " : $0 })
    }

    // MARK: - 任务档案

    /// 一节任务档案(各字段已抹过密钥)。`archivedAt` 是写下的时刻,记成「记入」字段:三个时刻都没有时(读不出的卡)
    /// 用它定日期,读回来同样定得出——不会写进去却读不回、查重失效
    static func render(_ archive: TaskArchive, archivedAt: Date) -> String {
        let date = archive.date ?? archivedAt
        var lines = ["## \(archive.taskID) · \(minute(date)) · \(headerKind(archive.kind))"]
        lines.append(field("说明", archive.instruction))
        lines.append(field("结果", result(archive)))
        if archive.round > 1 { lines.append(field("轮次", String(archive.round))) }
        if let at = archive.dispatchedAt { lines.append(field("派出", timestamp(at))) }
        if let at = archive.startedAt { lines.append(field("开工", timestamp(at))) }
        if let at = archive.endedAt { lines.append(field("结束", timestamp(at))) }
        lines.append(field("用时", duration(archive)))
        if archive.noticesRead != nil || archive.noticesUnread != nil {
            lines.append(field("捎话", "读到 \(archive.noticesRead ?? 0) 条,没读 \(archive.noticesUnread ?? 0) 条"))
        }
        lines.append("步骤:")
        lines += archive.steps.map { "- \(escapeTool(flat($0.tool))):\(flat($0.note))" }
        lines.append(field("记入", timestamp(archivedAt)))
        lines.append(field("原文", archive.journalID.map { "会话记录 \(flat($0))(留 30 天)" } ?? "无"))
        // 用量一行记在档案末尾(ADR-0026 第 3 节);没数据(旧任务、接口没回报)整行不出,与早先的档案逐字相同
        if let usage = archive.usage { lines.append(field("用量", usage)) }
        return lines.joined(separator: "\n") + "\n"
    }

    /// 标题里的类型:压成一行、去掉分隔用的 ·,空的写 ?(外来的类型名伪造不出第二个节标题或多一段标题)
    static func headerKind(_ kind: String?) -> String {
        let clean = flat(kind ?? "").filter { $0 != "·" }.trimmingCharacters(in: .whitespaces)
        return clean.isEmpty ? "?" : clean
    }

    private static func result(_ archive: TaskArchive) -> String {
        switch archive.outcome {
        case .completed: archive.conclusion.map { "完成——\($0)" } ?? "完成"
        case .failed: archive.failure.map { "失败——\($0)" } ?? "失败"
        case .stopped: archive.failure.map { "已停止——\($0)" } ?? "已停止"
        case .interrupted: "无(进程中断)"
        }
    }

    private static func duration(_ archive: TaskArchive) -> String {
        let steps = "\(archive.steps.count) 步"
        guard let end = archive.endedAt, let begin = archive.startedAt ?? archive.dispatchedAt else { return steps }
        let seconds = max(0, Int(end.timeIntervalSince(begin).rounded()))
        let text = seconds >= 60 ? "\(seconds / 60) 分 \(seconds % 60) 秒" : "\(seconds) 秒"
        return "\(text),\(steps)"
    }

    /// 一个月份文件 → 各节(从节标题起到下一个节标题前);节标题之前的内容不算
    static func taskSections(_ text: String) -> [Substring] {
        var sections: [Substring] = []
        var start: String.Index?
        var index = text.startIndex
        while index < text.endIndex {
            let lineEnd = text[index...].firstIndex(of: "\n") ?? text.endIndex
            if text[index..<lineEnd].hasPrefix("## ") {
                if let start { sections.append(text[start..<index]) }
                start = index
            }
            index = lineEnd < text.endIndex ? text.index(after: lineEnd) : text.endIndex
        }
        if let start { sections.append(text[start...]) }
        return sections
    }

    /// 一节读回的样子:档案、定日期的时刻(结束 / 派出 / 开工 / 记入,依次取)、写全了没有(有「原文」一行才算写全)
    struct ParsedTask {
        let archive: TaskArchive
        let date: Date?
        let isComplete: Bool
    }

    /// 一节 → 任务档案;标题读不出、任务号写法不对返回 nil
    static func parseTask(_ section: Substring) -> TaskArchive? {
        parseTaskSection(section)?.archive
    }

    static func parseTaskSection(_ section: Substring) -> ParsedTask? {
        let lines = section.split(separator: "\n", omittingEmptySubsequences: false)
        guard let header = lines.first, header.hasPrefix("## ") else { return nil }
        let parts = header.dropFirst(3).components(separatedBy: " · ")
        guard parts.count == 3, TaskArchive.isWellFormedTaskID(parts[0]) else { return nil }
        let stepsAt = lines.firstIndex { $0 == "步骤:" }
        let fieldLines = Array(lines.dropFirst()).filter { !$0.hasPrefix("- ") }
        let values = fields(fieldLines)
        var steps: [TaskArchive.Step] = []
        if let stepsAt {
            for line in lines[(stepsAt + 1)...] {
                guard line.hasPrefix("- ") else { break }
                let (tool, note) = splitStep(line.dropFirst(2))
                steps.append(.init(tool: tool, note: note))
            }
        }
        let (outcome, conclusion, failure) = parseResult(values["结果"] ?? "")
        let notices = values["捎话"].map(parseNotices)
        let kind = parts[2].trimmingCharacters(in: .whitespaces)
        let archive = TaskArchive(
            taskID: parts[0], kind: kind == "?" ? nil : kind, instruction: values["说明"] ?? "",
            outcome: outcome, conclusion: conclusion, failure: failure,
            dispatchedAt: values["派出"].flatMap(parseTimestamp), startedAt: values["开工"].flatMap(parseTimestamp),
            endedAt: values["结束"].flatMap(parseTimestamp), steps: steps, journalID: values["原文"].flatMap(parseJournal),
            noticesRead: notices?.0, noticesUnread: notices?.1, usage: values["用量"], round: values["轮次"].flatMap { Int($0) } ?? 1)
        return ParsedTask(archive: archive, date: archive.date ?? values["记入"].flatMap(parseTimestamp),
                          isComplete: values["原文"] != nil)
    }

    /// 步骤行里的工具名:反斜杠与冒号前补反斜杠(MCP 一类的工具名带冒号),读回时认第一个没转义的冒号
    static func escapeTool(_ tool: String) -> String {
        tool.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: ":", with: "\\:")
    }

    /// 一行步骤(去掉「- 」之后)→ 工具名、一句话结果
    static func splitStep(_ body: Substring) -> (String, String) {
        var tool = ""
        var index = body.startIndex
        while index < body.endIndex {
            let character = body[index]
            if character == "\\", body.index(after: index) < body.endIndex {
                index = body.index(after: index)
                tool.append(body[index])
            } else if character == ":" {
                return (tool, String(body[body.index(after: index)...]))
            } else {
                tool.append(character)
            }
            index = body.index(after: index)
        }
        return (tool, "")
    }

    private static func parseResult(_ text: String) -> (TaskArchive.Outcome, String?, String?) {
        func detail(after word: String) -> String? {
            let rest = text.dropFirst(word.count)
            return rest.hasPrefix("——") ? String(rest.dropFirst(2)) : nil
        }
        if text.hasPrefix("完成") { return (.completed, detail(after: "完成"), nil) }
        if text.hasPrefix("已停止") { return (.stopped, nil, detail(after: "已停止")) }
        if text.hasPrefix("失败") { return (.failed, nil, detail(after: "失败")) }
        return (.interrupted, nil, nil)
    }

    private static func parseNotices(_ text: String) -> (Int?, Int?) {
        let numbers = text.split { !$0.isNumber }.compactMap { Int($0) }
        return (numbers.first, numbers.dropFirst().first)
    }

    private static func parseJournal(_ text: String) -> String? {
        guard text.hasPrefix("会话记录 ") else { return nil }
        let rest = text.dropFirst("会话记录 ".count)
        return String(rest.prefix { $0 != "(" && $0 != " " })
    }

    // MARK: - 检查点与笔记(一条一个文件)

    static func render(_ checkpoint: CheckpointArchive, id: String) -> String {
        let origin = "\(checkpoint.journalID.map { "会话记录 \(flat($0)) " } ?? "")#\(checkpoint.ledgerSeq)"
        return [
            "# 检查点 \(id) · \(minute(checkpoint.recordedAt))",
            field("出处", origin),
            field("时间", timestamp(checkpoint.recordedAt)),
            "",
            checkpoint.text,
        ].joined(separator: "\n") + "\n"
    }

    static func render(_ note: MemoryNote, id: String) -> String {
        var origin = note.ledgerSeq.map { "会话记录 #\($0)" } ?? "会话记录(序号不明)"
        if let input = note.inputID { origin += "(输入 \(flat(input)))" }
        var lines = ["# 笔记 \(id) · \(minute(note.savedAt))", field("出处", origin)]
        if let context = note.context { lines.append(field("原话", context)) }
        lines += [field("时间", timestamp(note.savedAt)), "", note.text]
        return lines.joined(separator: "\n") + "\n"
    }

    /// 一条一个文件的记忆:头部字段与正文(第一个空行之后,原样;去掉文件末尾那个换行)
    static func split(file text: String) -> (fields: [String: String], body: String) {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        let blank = lines.firstIndex { $0.isEmpty } ?? lines.endIndex
        let head = fields(Array(lines[min(1, blank)..<blank]))
        var body = blank < lines.endIndex ? lines[(blank + 1)...].joined(separator: "\n") : ""
        if body.hasSuffix("\n") { body.removeLast() }
        return (head, body)
    }

    /// 检查点存档的出处 → (会话记录段 id, 账序号)
    static func checkpointOrigin(_ text: String) -> (journalID: String?, seq: Int)? {
        guard let hash = text.lastIndex(of: "#"), let seq = Int(text[text.index(after: hash)...]) else { return nil }
        let head = text[..<hash].trimmingCharacters(in: .whitespaces)
        let journal = head.hasPrefix("会话记录 ") ? String(head.dropFirst("会话记录 ".count)) : nil
        return (journal, seq)
    }

    // MARK: - 一行说明(4.9 第 4 条)

    /// 一行说明最多几个字
    static let lineLimit = 60

    /// 头一句:去掉首尾空白,到第一个句末标点或换行为止;超长截断加省略号
    static func headSentence(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let enders: Set<Character> = ["。", "！", "？", "!", "?", "；", ";"]
        var sentence = ""
        for character in trimmed {
            if character.isNewline { break }
            sentence.append(character)
            if enders.contains(character) { break }
        }
        let clean = sentence.trimmingCharacters(in: .whitespaces)
        return clean.count > lineLimit ? String(clean.prefix(lineLimit)) + "…" : clean
    }

    /// 检查点里「当前工作」一段的头一句:标题同一行冒号后有字就取它,否则取标题下第一个非空行;找不到返回 nil
    static func currentWork(in checkpoint: String) -> String? {
        let lines = checkpoint.split(whereSeparator: \.isNewline)
        let markers = CharacterSet(charactersIn: "#*-–—•·.、)）一二三四五六七八九十").union(.decimalDigits).union(.whitespaces)
        func heading(_ line: Substring) -> Substring? {
            let body = line.drop { $0.unicodeScalars.allSatisfy(markers.contains) }
            return body.hasPrefix("当前工作") ? body.dropFirst("当前工作".count) : nil
        }
        guard let at = lines.firstIndex(where: { heading($0) != nil }), let rest = heading(lines[at]) else { return nil }
        let inline = rest.drop { $0 == "*" || $0 == ":" || $0 == "：" || $0.isWhitespace }
        if !inline.isEmpty { return headSentence(String(inline)) }
        let next = lines[(at + 1)...].first { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        return next.map { headSentence(String($0.drop { $0 == "-" || $0 == "*" || $0.isWhitespace })) }
    }
}
