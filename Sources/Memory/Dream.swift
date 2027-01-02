import Foundation

/// 梦境要对长期记忆做的一处改动(ADR-0068 第 8 条),模型交来的样子
public struct DreamChange: Codable, Sendable, Equatable {
    public enum Action: String, Codable, Sendable, CaseIterable {
        case remove, merge, change, add
    }

    public let action: Action
    /// user(USER.md)或 memory(MEMORY.md)
    public let file: String
    /// 新写的那一行(add、change、merge)
    public let line: String?
    /// 要动的那一行(change、remove)
    public let old: String?
    /// 要并成一条的那几行(merge)
    public let olds: [String]?
    /// 依据:用户那句话在材料里的序号
    public let said: Int?
    public let why: String?

    public init(action: Action, file: String, line: String? = nil, old: String? = nil, olds: [String]? = nil, said: Int? = nil,
                why: String? = nil) {
        self.action = action
        self.file = file
        self.line = line
        self.old = old
        self.olds = olds
        self.said = said
        self.why = why
    }
}

/// 模型交来的一份:当天那一篇与改动清单。分两段写,不放进一个 JSON:长正文塞进 JSON 字符串,换行一没转义就整份作废
public struct DreamReply: Sendable, Equatable {
    public let article: String
    public let changes: [DreamChange]
    /// 该更新或新建的主题页;没写这一段就是没有
    public let topics: [DreamTopic]

    /// 认不出两段、清单不是数组的抛错(整份重来);清单里单独一条写坏了只丢那一条
    public init(parsing text: String) throws {
        guard let article = Self.section("day", in: text), !article.isEmpty else { throw LongTermRejected(description: "回复里没有当天那一篇") }
        guard let list = Self.list("changes", in: text) else { throw LongTermRejected(description: "回复里没有改动清单") }
        self.article = article
        do {
            changes = try JSONDecoder().decode([Lossy<DreamChange>].self, from: list).compactMap(\.value)
        } catch {
            throw LongTermRejected(description: "改动清单读不懂:\(error.localizedDescription)")
        }
        let wanted = Self.list("topics", in: text).flatMap { try? JSONDecoder().decode([Lossy<DreamTopic>].self, from: $0) }?.compactMap(\.value) ?? []
        topics = Array(wanted.prefix(TopicPage.perNight))
    }

    private struct Lossy<T: Decodable>: Decodable {
        let value: T?

        init(from decoder: any Decoder) throws { value = try? T(from: decoder) }
    }

    /// 那一段里的 JSON 数组;外面包了代码框的也认
    private static func list(_ tag: String, in text: String) -> Data? {
        guard let list = section(tag, in: text), let start = list.firstIndex(of: "["), let end = list.lastIndex(of: "]"), start < end else { return nil }
        return Data(list[start...end].utf8)
    }

    private static func section(_ tag: String, in text: String) -> String? {
        guard let open = text.range(of: "<\(tag)>"),
              let close = text.range(of: "</\(tag)>", options: .backwards, range: open.upperBound..<text.endIndex) else { return nil }
        return text[open.upperBound..<close.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// 梦境说要动的一个主题页
public struct DreamTopic: Codable, Sendable, Equatable {
    public let title: String
    public let why: String?
    /// 说的是同一件事、要并进这一页的旧页(主题页太多时才认)
    public let merge: [String]?

    public init(title: String, why: String? = nil, merge: [String]? = nil) {
        self.title = title
        self.why = why
        self.merge = merge
    }
}

/// 一晚对长期记忆改成了什么
public struct DreamOutcome: Sendable, Equatable {
    /// 做了的:哪一条、写进去的样子
    public struct Done: Sendable, Equatable {
        public let change: DreamChange
        public let text: String
    }

    public struct Skipped: Sendable, Equatable {
        public let change: DreamChange
        public let reason: String
    }

    public internal(set) var done: [Done] = []
    public internal(set) var skipped: [Skipped] = []
    /// 写好的主题页
    public internal(set) var pages: [String] = []
    /// 没写成的主题页与原因
    public internal(set) var skippedPages: [String] = []
    /// 并掉的旧页:并掉的 → 并进了哪一页
    public internal(set) var absorbed: [String: String] = [:]

    public init() {}

    public var counts: DreamCounts {
        func count(_ actions: DreamChange.Action...) -> Int { done.filter { actions.contains($0.change.action) }.count }
        return DreamCounts(added: count(.add), changed: count(.change), removed: count(.remove), merged: count(.merge),
                           pages: Set(pages))
    }
}

/// 加了几条、改了几条……给人看的一句
public struct DreamCounts: Sendable, Equatable {
    public var added: Int, changed: Int, removed: Int, merged: Int
    /// 动了哪几个主题页;补好几天时同一页只算一个
    public var pages: Set<String>

    public init(added: Int = 0, changed: Int = 0, removed: Int = 0, merged: Int = 0, pages: Set<String> = []) {
        (self.added, self.changed, self.removed, self.merged, self.pages) = (added, changed, removed, merged, pages)
    }

    public var isEmpty: Bool { added + changed + removed + merged + pages.count == 0 }

    public var text: String {
        let parts = [("加", added), ("改", changed), ("并", merged), ("删", removed)].filter { $0.1 > 0 }.map { "\($0.0) \($0.1) 条" }
            + (pages.isEmpty ? [] : ["更新 \(pages.count) 个主题页"])
        return parts.isEmpty ? "长期记忆没有改动" : parts.joined(separator: "、")
    }

    public static func + (lhs: DreamCounts, rhs: DreamCounts) -> DreamCounts {
        DreamCounts(added: lhs.added + rhs.added, changed: lhs.changed + rhs.changed, removed: lhs.removed + rhs.removed,
                    merged: lhs.merged + rhs.merged, pages: lhs.pages.union(rhs.pages))
    }
}

extension LongTermMemory {
    /// 一晚最多加几条
    static let addedPerNight = 10

    /// 照清单改(ADR-0068 第 11 条):过不了把关的那几条不做,其余照做。`said` 是材料里用户那几句话的序号,
    /// `day` 是整理的那一天(新写的行尾带它)
    /// `pages`:改好的主题页,与长期记忆算同一次改动,一起退得回。`merging`:某页写成了才拿掉的旧页
    public func dream(_ changes: [DreamChange], pages: [TopicPage] = [], merging: [String: [String]] = [:], said: Set<Int>,
                      day: String) throws -> DreamOutcome {
        var blank = DreamOutcome()
        var texts: [String: String] = [:]
        for page in pages {
            do {
                let checked = try page.checked()
                let old = try Self.text(at: Self.url(ofPage: page.title, in: directory))
                guard TopicPage.split(old, title: page.title).body != checked.body else { continue }
                texts[page.title] = checked.text(day: day)
                blank.pages.append(page.title)
                for source in merging[page.title] ?? [] {
                    texts[source] = ""
                    blank.absorbed[source] = page.title
                }
            } catch {
                blank.skippedPages.append("\(page.title)(\(error))")
            }
        }
        return try update(note: { "梦境(\(day)):\($0.counts.text)" }, day: day, pages: texts) { [blank] draft in
            let gone = Self.removable(of: LongTermFile.allCases.reduce(0) { $0 + draft.entries(of: $1).count })
            // 先腾地方再写新的:满了的文件删掉过时的才加得进
            let ordered = DreamChange.Action.allCases.flatMap { action in changes.filter { $0.action == action } }
            return ordered.reduce(into: blank) { outcome, change in
                do {
                    try Self.check(change, said: said, after: outcome, removable: gone)
                    var trial = draft // 一条做到一半不成(并了一行、另一行认不准),整条不算
                    let text = try trial.apply(change)
                    draft = trial
                    outcome.done.append(.init(change: change, text: text))
                } catch {
                    outcome.skipped.append(.init(change: change, reason: "\(error)"))
                }
            }
        }
    }

    /// 一晚最多删(含并掉)几行:两成;不到 20 行时最多 4 行
    static func removable(of entries: Int) -> Int { entries < 20 ? 4 : entries / 5 }

    private static func check(_ change: DreamChange, said: Set<Int>, after outcome: DreamOutcome, removable: Int) throws {
        // 新的说法要指得出是用户哪句话说的;删与并可以没有(到期、重复,没有新的话可指),指了就得对得上
        if let number = change.said {
            guard said.contains(number) else { throw LongTermRejected(description: "序号 \(number) 不是用户说的话") }
        } else if change.action == .add || change.action == .change {
            throw LongTermRejected(description: "没写是用户哪句话说的")
        }
        if change.action == .add, outcome.counts.added >= addedPerNight {
            throw LongTermRejected(description: "一晚最多加 \(addedPerNight) 条")
        }
        let gone = outcome.done.reduce(0) { $0 + $1.change.removes }
        guard gone + change.removes <= removable else { throw LongTermRejected(description: "一晚最多删掉 \(removable) 条") }
    }
}

extension DreamChange {
    /// 做了会少几行
    var removes: Int {
        switch action {
        case .add, .change: 0
        case .remove: 1
        case .merge: max(0, (olds?.count ?? 0) - 1)
        }
    }
}

extension LongTermDraft {
    fileprivate mutating func apply(_ change: DreamChange) throws -> String {
        guard let file = LongTermFile.allCases.first(where: { $0.rawValue.lowercased().hasPrefix(change.file.lowercased()) }) else {
            throw LongTermRejected(description: "没有「\(change.file)」这个文件")
        }
        switch (change.action, change.line, change.old, change.olds) {
        case (.add, let line?, _, _):
            return "\(file.rawValue) 加:" + Self.plain(try add(line, to: file))
        case (.change, let line?, let old?, _):
            let changed = try self.change(old, to: line, in: file)
            guard Self.undated(changed.old) != Self.undated(changed.new) else { throw LongTermRejected(description: "和原来一样") }
            return "\(file.rawValue) 改:\(Self.plain(changed.old)) → \(Self.plain(changed.new))"
        case (.remove, _, let old?, _):
            return "\(file.rawValue) 删:" + Self.plain(try remove(old, from: file))
        case (.merge, let line?, _, let olds?) where olds.count > 1:
            // 并只许把原有的字合起来:比原来几行加起来还长,就是编了新的
            guard line.count <= olds.reduce(0, { $0 + $1.count }) else { throw LongTermRejected(description: "并出来的比原来几行还长") }
            let others = try olds.dropFirst().map { try remove($0, from: file) }
            let changed = try self.change(olds[0], to: line, in: file)
            return "\(file.rawValue) 并:\(([changed.old] + others).map(Self.plain).joined(separator: " + ")) → \(Self.plain(changed.new))"
        default:
            throw LongTermRejected(description: "这一条没写全")
        }
    }
}
