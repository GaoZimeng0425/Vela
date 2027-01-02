import Foundation

/// 记忆目录(ADR-0024 4.9 第 10 条):每次主 Agent 请求的尾部带一份,每条一行——编号、日期、一行说明,不带正文。
/// 目录有上限,超了按类留:主题页只列最近更新的那些,笔记全留(少而重要);检查点存档只留最近一条(旧的已被新的盖过);其余名额给任务档案,留最近的。
/// 不在目录里的旧条目照常查得到(按任务号,或按时间范围要候选清单)。
public struct MemoryCatalog: Sendable, Equatable {
    /// 默认上限:80 条
    public static let defaultLimit = 80
    /// 主题页最多列几页:页只增不减,全列会把任务档案挤出目录。没列出的照样搜得到,再聊到更新了就回来
    public static let pageLimit = 30

    /// 进目录的条目(主题页在前,再是笔记,然后是最近的检查点,再是任务档案;各自新到旧)
    public let entries: [MemoryEntry]
    /// 因上限没进目录的条数
    public let omittedCount: Int
    /// 其中主题页几页
    public let omittedPages: Int

    public init(_ all: [MemoryEntry], limit: Int = MemoryCatalog.defaultLimit) {
        let newestFirst = all.reversed()
        let notes = newestFirst.filter { $0.kind == .page }.prefix(Self.pageLimit) + newestFirst.filter { $0.kind == .note }
        let checkpoint = newestFirst.first { $0.kind == .checkpointArchive }.map { [$0] } ?? []
        let room = max(0, limit - notes.count - checkpoint.count)
        let tasks = newestFirst.filter { $0.kind == .taskArchive }.prefix(room)
        entries = notes + checkpoint + tasks
        omittedCount = all.count - entries.count
        omittedPages = max(0, all.filter { $0.kind == .page }.count - Self.pageLimit)
    }

    /// 请求尾部的写法;没有记忆时为空串(这一步不带)。
    /// 一行说明去掉尖括号(不让记忆里的文字冒充块的边界)。
    public func render() -> String {
        guard !entries.isEmpty else { return "" }
        let lines = entries.map(Self.row)
        let pages = omittedPages > 0 ? ",其中 \(omittedPages) 页是主题页(按关键词找)" : ""
        let more = omittedCount > 0 ? ["另有 \(omittedCount) 条更早的没列出\(pages)(按任务号或时间范围用 search_history 找)"] : []
        return (["<vela:memory>"] + lines + more + ["</vela:memory>"]).joined(separator: "\n")
    }

    /// 一行:编号 日期 类别:一行说明
    public static func row(_ entry: MemoryEntry) -> String {
        "\(clean(entry.id)) \(MemoryMarkdown.day(entry.date)) \(entry.kind.label):\(clean(entry.line))"
    }

    static func clean(_ line: String) -> String {
        MemoryMarkdown.flat(line).filter { $0 != "<" && $0 != ">" }
    }
}

/// 候选清单(ADR-0024 4.9 第 3 条第二种问法的第一步):时间范围内每条记忆的一行说明,
/// 字面上对得上的排在前面(内部按时间新到旧),对不上的也留着、按时间新到旧排在后面,合起来截到上限。
/// 模型从里面挑,再按编号取正文。
public struct MemoryCandidates: Sendable, Equatable {
    /// 默认上限:30 条
    public static let defaultLimit = 30

    /// 进清单的条目(对得上的在前)
    public let entries: [MemoryEntry]
    /// 字面对得上的有几条(清单里排在最前的这么多条)
    public let matchedCount: Int
    /// 时间范围内一共几条(超过上限的被截掉)
    public let totalInRange: Int

    /// `query` 为空或 nil 时只按时间排;字面匹配不分大小写,看一行说明与正文
    public init(_ all: [MemoryEntry], query: String?, in range: DateInterval, limit: Int = MemoryCandidates.defaultLimit) {
        let inRange = all.filter { range.contains($0.date) }.reversed()
        let needle = query?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let isMatch: (MemoryEntry) -> Bool = { entry in
            !needle.isEmpty && (entry.line.localizedCaseInsensitiveContains(needle) || entry.body.localizedCaseInsensitiveContains(needle))
        }
        let matched = inRange.filter(isMatch)
        let rest = inRange.filter { !isMatch($0) }
        entries = Array((matched + rest).prefix(max(0, limit)))
        matchedCount = min(matched.count, entries.count)
        totalInRange = inRange.count
    }

    /// 被上限截掉了
    public var isTruncated: Bool { totalInRange > entries.count }
}

extension MemoryStore {
    /// 现画一份记忆目录。每天一篇不进目录(按日期就找得到);笔记在头一次梦境读过之后也不进,免得与长期记忆两处说法打架
    public func catalog(limit: Int = MemoryCatalog.defaultLimit) -> MemoryCatalog {
        let all = entries()
        let dreamt = all.contains { $0.kind == .day }
        return MemoryCatalog(all.filter { $0.kind != .day && !(dreamt && $0.kind == .note) }, limit: limit)
    }

    /// 时间范围内的候选清单
    public func candidates(matching query: String?, in range: DateInterval,
                           limit: Int = MemoryCandidates.defaultLimit) -> MemoryCandidates {
        MemoryCandidates(entries(), query: query, in: range, limit: limit)
    }
}
