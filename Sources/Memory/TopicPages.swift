import Foundation

/// 主题页(ADR-0068 第 15 条):`wiki/标题.md`,一个主题一页,写现在是什么样。只有梦境写;标题就是编号,
/// 在访达里也认得出。`index.md` 每页一行,由程序从各页生成
public struct TopicPage: Sendable, Equatable {
    /// 一页最多几个字
    public static let limit = 3_000
    /// 一晚最多动几页
    public static let perNight = 5
    /// 一页最多并进几页旧的
    public static let mergedAtOnce = 3
    static let dateField = "更新"
    static let indexName = "index"

    public let title: String
    public let body: String

    public init(title: String, body: String) {
        self.title = title
        self.body = body
    }

    /// 读回来的一页,不带程序写的头部
    public init(_ entry: MemoryEntry) {
        self.init(title: entry.id, body: Self.split(entry.body, title: entry.id).body)
    }

    /// 更新的那一天与正文。只去掉开头程序写的那两行:用户手改过、没了空行或头部的,一个字都不能当头部丢掉
    static func split(_ text: String, title: String) -> (day: Date?, body: String) {
        var day: Date?
        let lines = MemoryMarkdown.normalizingNewlines(text).split(separator: "\n", omittingEmptySubsequences: false).drop { line in
            let line = line.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line == "# \(title)" { return true }
            guard let written = MemoryMarkdown.fields([Substring(line)])[dateField].flatMap(MemoryStore.noon) else { return false }
            day = day ?? written
            return true
        }
        return (day, lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// 模型起的标题里,文件名不能用的字换成「-」(「Slack/Gmail 插件」→「Slack-Gmail 插件」):不为一个字丢掉整页
    public static func fileSafe(title: String) -> String {
        String(title.map { forbidden.contains($0) ? "-" : $0 }).trimmingCharacters(in: .whitespaces)
    }

    private static let forbidden = "/\\:<>\""

    /// 标题要当文件名,也要当编号:不能和别的记忆的编号撞上
    public static func isValid(title: String) -> Bool {
        (2...40).contains(title.count) && title == title.trimmingCharacters(in: .whitespaces) && !title.hasPrefix(".")
            && !title.contains { $0.isNewline || forbidden.contains($0) } && title.lowercased() != indexName
            && MemoryStore.noon(of: title) == nil && !MemoryStore.isWellFormedFileID(title) && !title.hasPrefix("t-")
    }

    func text(day: String) -> String { "# \(title)\n\(Self.dateField):\(day)\n\n\(body)\n" }

    /// 交来的一页写不写得进;写得进的抹过密钥
    func checked() throws -> TopicPage {
        guard Self.isValid(title: title) else { throw LongTermRejected(description: "标题当不了文件名") }
        guard !body.isEmpty, body.count <= Self.limit else { throw LongTermRejected(description: "\(body.count) 字,一页要在 1 到 \(Self.limit) 字") }
        return TopicPage(title: title, body: SecretRedactor.redact(body))
    }

    /// 从模型的回复里认出各页:`<page title="标题">…</page>`
    public static func parse(_ text: String) -> [TopicPage] {
        text.matches(of: /<page title="([^"\n]+)">(.*?)<\/page>/.dotMatchesNewlines()).map {
            let title = String($0.1).trimmingCharacters(in: .whitespaces)
            return TopicPage(title: title, body: split(String($0.2), title: title).body)
        }
    }
}

extension LongTermMemory {
    /// 主题页的目录文件(设置页打开它)
    public var topicIndex: URL { Self.pages(in: directory).appendingPathComponent(TopicPage.indexName + ".md") }

    public var topicCount: Int { Self.pageTitles(in: directory).count }

    public func url(ofPage title: String) -> URL { Self.url(ofPage: title, in: directory) }

    static func pages(in folder: URL) -> URL { folder.appendingPathComponent("wiki") }

    static func url(ofPage title: String, in folder: URL) -> URL { pages(in: folder).appendingPathComponent(title + ".md") }

    static func pageTitles(in folder: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: pages(in: folder).path)) ?? [])
            .filter { $0.hasSuffix(".md") }.map { String($0.dropLast(3)) }.filter(TopicPage.isValid).sorted()
    }

    static func indexText(in folder: URL) -> String {
        let rows = pageTitles(in: folder).compactMap { title -> String? in
            guard let text = try? String(contentsOf: url(ofPage: title, in: folder), encoding: .utf8) else { return nil }
            return "- [\(title)](<\(title).md>):\(MemoryMarkdown.headSentence(TopicPage.split(text, title: title).body))"
        }
        return (["# 主题页", ""] + rows).joined(separator: "\n") + "\n"
    }
}

extension MemoryStore {
    var wikiDirectory: URL { LongTermMemory.pages(in: directory) }

    /// 手改过、头部没了的也认:时刻退回文件的修改时间
    static func pageEntry(_ text: String, url: URL) -> MemoryEntry? {
        let title = url.deletingPathExtension().lastPathComponent
        guard TopicPage.isValid(title: title) else { return nil }
        let (day, body) = TopicPage.split(text, title: title)
        let modified = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
        return MemoryEntry(id: title, kind: .page, date: day ?? modified ?? .distantPast,
                           line: MemoryMarkdown.headSentence(body), body: text.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}
