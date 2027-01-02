import Foundation

/// 每天一篇(ADR-0068 ②):梦境写的 `days/yyyy-MM-dd.md`。那一篇在,就算那天整理过了,不另记状态
extension MemoryStore {
    /// 一篇:第一行日期,第二行什么时候整理的、长期记忆改了几条,空一行之后是正文
    public struct DayArticle: Sendable, Equatable {
        /// yyyy-MM-dd
        public let day: String
        public let writtenAt: Date
        public let counts: DreamCounts
        public let body: String

        public init(day: String, writtenAt: Date, counts: DreamCounts, body: String) {
            self.day = day
            self.writtenAt = writtenAt
            self.counts = counts
            self.body = body
        }
    }

    /// 整理过的日子,从早到晚
    public func dreamtDays() -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: daysDirectory.path)) ?? []
        return names.filter { $0.hasSuffix(".md") }.map { String($0.dropLast(3)) }.filter { Self.noon(of: $0) != nil }.sorted()
    }

    public func url(ofDay day: String) -> URL { daysDirectory.appendingPathComponent(day + ".md") }

    /// 最近一篇的第二行(设置页用):什么时候做的、改了几条
    public func lastDream() -> (day: String, summary: String)? {
        guard let day = dreamtDays().last, let text = try? String(contentsOf: url(ofDay: day), encoding: .utf8) else { return nil }
        return (day, MemoryMarkdown.split(file: text).fields[Self.dreamField] ?? "")
    }

    private var firstDayURL: URL { daysDirectory.appendingPathComponent(".first") }

    /// 梦境头一次打算从哪天整理起;一篇都没写成之前靠它记着
    public func firstDay() -> String? {
        let day = try? String(contentsOf: firstDayURL, encoding: .utf8)
        return day.flatMap { Self.noon(of: $0) == nil ? nil : $0 }
    }

    /// 已经记过的不改;写不进就算了,照旧按最近几天补
    public func rememberFirstDay(_ day: String) {
        guard firstDay() == nil else { return }
        do {
            try FileManager.default.createDirectory(at: daysDirectory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try Data(day.utf8).write(to: firstDayURL, options: .atomic)
        } catch {
            return
        }
    }

    static let dreamField = "梦境"

    static func dayText(_ article: DayArticle) -> String {
        """
        # \(article.day)
        \(dreamField):\(MemoryMarkdown.minute(article.writtenAt)) 整理,\(article.counts.text)

        \(SecretRedactor.redact(article.body))

        """
    }

    static func dayEntry(_ text: String, url: URL) -> MemoryEntry? {
        let day = url.deletingPathExtension().lastPathComponent
        guard let date = noon(of: day) else { return nil }
        return MemoryEntry(id: day, kind: .day, date: date, line: MemoryMarkdown.headSentence(MemoryMarkdown.split(file: text).body),
                           body: text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// 那天中午:按时间范围找时,当天的零点与末尾都算在里面
    static func noon(of day: String) -> Date? {
        let parts = day.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.map(\.count) == [4, 2, 2], let year = Int(parts[0]), let month = Int(parts[1]), let date = Int(parts[2]) else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        guard let noon = calendar.date(from: DateComponents(year: year, month: month, day: date, hour: 12)), MemoryMarkdown.day(noon) == day else {
            return nil
        }
        return noon
    }
}
