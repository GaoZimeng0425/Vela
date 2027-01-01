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

    /// 认不出两段、清单不是数组的抛错(整份重来);清单里单独一条写坏了只丢那一条
    public init(parsing text: String) throws {
        guard let article = Self.section("day", in: text), !article.isEmpty else { throw LongTermRejected(description: "回复里没有当天那一篇") }
        guard let list = Self.section("changes", in: text), let start = list.firstIndex(of: "["), let end = list.lastIndex(of: "]"),
              start < end else { throw LongTermRejected(description: "回复里没有改动清单") }
        self.article = article
        do {
            changes = try JSONDecoder().decode([Lossy].self, from: Data(list[start...end].utf8)).compactMap(\.change)
        } catch {
            throw LongTermRejected(description: "改动清单读不懂:\(error.localizedDescription)")
        }
    }

    private struct Lossy: Decodable {
        let change: DreamChange?

        init(from decoder: any Decoder) throws { change = try? DreamChange(from: decoder) }
    }

    private static func section(_ tag: String, in text: String) -> String? {
        guard let open = text.range(of: "<\(tag)>"),
              let close = text.range(of: "</\(tag)>", options: .backwards, range: open.upperBound..<text.endIndex) else { return nil }
        return text[open.upperBound..<close.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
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

    public init() {}

    public var counts: DreamCounts {
        func count(_ actions: DreamChange.Action...) -> Int { done.filter { actions.contains($0.change.action) }.count }
        return DreamCounts(added: count(.add), changed: count(.change), removed: count(.remove), merged: count(.merge))
    }
}

/// 加了几条、改了几条……给人看的一句
public struct DreamCounts: Sendable, Equatable {
    public var added: Int, changed: Int, removed: Int, merged: Int

    public init(added: Int = 0, changed: Int = 0, removed: Int = 0, merged: Int = 0) {
        (self.added, self.changed, self.removed, self.merged) = (added, changed, removed, merged)
    }

    public var isEmpty: Bool { added + changed + removed + merged == 0 }

    public var text: String {
        let parts = [("加", added), ("改", changed), ("并", merged), ("删", removed)].filter { $0.1 > 0 }.map { "\($0.0) \($0.1) 条" }
        return parts.isEmpty ? "长期记忆没有改动" : parts.joined(separator: "、")
    }

    public static func + (lhs: DreamCounts, rhs: DreamCounts) -> DreamCounts {
        DreamCounts(added: lhs.added + rhs.added, changed: lhs.changed + rhs.changed, removed: lhs.removed + rhs.removed,
                    merged: lhs.merged + rhs.merged)
    }
}

extension LongTermMemory {
    /// 一晚最多加几条
    static let addedPerNight = 10

    /// 照清单改(ADR-0068 第 11 条):过不了把关的那几条不做,其余照做。`said` 是材料里用户那几句话的序号,
    /// `day` 是整理的那一天(新写的行尾带它)
    public func dream(_ changes: [DreamChange], said: Set<Int>, day: String) throws -> DreamOutcome {
        try update(note: { "梦境(\(day)):\($0.counts.text)" }, day: day) { draft in
            let gone = Self.removable(of: LongTermFile.allCases.reduce(0) { $0 + draft.entries(of: $1).count })
            // 先腾地方再写新的:满了的文件删掉过时的才加得进
            let ordered = DreamChange.Action.allCases.flatMap { action in changes.filter { $0.action == action } }
            return ordered.reduce(into: DreamOutcome()) { outcome, change in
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
