import Foundation
import Session

/// 一张卡上写的家谱(ADR-0044):由 `TaskLineage` 现推的一份值,卡、浮窗与读屏念的都从这里取。卡只提上一级与直接下级,
/// 「还有几件没做完」与停止按钮数整棵
struct TaskKinship: Equatable {
    /// 一件下级:状态与名字(`fullName` 悬停看)
    struct Item: Equatable, Identifiable {
        let id: String
        let stage: ChatFeed.TaskEntry.Stage
        let name: String
        let fullName: String
    }

    /// 派它的那件;主 Agent 派的、上级不在手上的为 nil
    var dispatcher: Item?
    /// 直接下级,按派出先后
    var children: [Item] = []
    /// 在等的(没结束的直接下级);没在等为 nil
    var awaited: [Item]?
    /// 整棵里还没结束的
    var unfinished: [Item] = []
    /// 整棵派出的件数,满提醒线、又还有没做完的最上面那件才有
    var longChain: Int?
    var isFinished = false

    static let none = TaskKinship()

    /// 一行里最多写几个名字
    static let namedLimit = 2
    /// 展开那一节最多列几件
    static let listedLimit = 8
    /// 名字最多几个字
    static let nameLimit = 24
    static let sourceLimit = 500
    static let markLimit = 4

    init() {}

    @MainActor
    init(_ taskID: String, in lineage: TaskLineage, longChainAt: Int? = nil) {
        dispatcher = lineage.parent(of: taskID).map(Self.item)
        children = lineage.children(of: taskID).map(Self.item)
        awaited = lineage.awaited(by: taskID)?.map(Self.item)
        unfinished = lineage.unfinishedDescendants(of: taskID).map(Self.item)
        isFinished = lineage.entry(taskID)?.stage.isFinished == true
        if dispatcher == nil, !unfinished.isEmpty {
            let total = lineage.descendants(of: taskID).count
            longChain = total >= (longChainAt ?? WorkerAgentPool.chainReminderCount) ? total : nil
        }
    }

    // MARK: - 写什么

    var dispatcherLine: String? { dispatcher.map { "由「\($0.name)」派出" } }

    var waitingLine: String? {
        guard let awaited else { return nil }
        return awaited.isEmpty ? "等的都回来了,接着做" : "在等 \(awaited.count) 件:\(Self.names(awaited))"
    }

    /// 自己已经结束、下面还有没做完的:件数那半句与带名字的整句
    var leftover: (count: String, line: String)? {
        guard isFinished, !unfinished.isEmpty else { return nil }
        let count = "它派出的还有 \(unfinished.count) 件没做完"
        return (count, "\(count):\(Self.names(unfinished))")
    }

    var stopLeftoverTitle: String { "停掉这 \(unfinished.count) 件" }

    var stopHint: String { unfinished.isEmpty ? "停止这件任务" : "停止这件任务和它派出的 \(unfinished.count) 件" }

    var longChainLine: String? { longChain.map { "已派出 \($0) 件" } }

    var sectionTitle: String? { children.isEmpty ? nil : "它派出的 \(children.count) 件" }

    var listed: [Item] { Array(children.prefix(Self.listedLimit)) }

    var moreLine: String? {
        let more = children.count - Self.listedLimit
        return more > 0 ? "还有 \(more) 件" : nil
    }

    /// 读屏念的几句
    var spoken: [String] {
        [dispatcherLine, awaited.map { $0.isEmpty ? "等的都回来了" : "在等 \($0.count) 件" }, leftover?.count, longChainLine].compactMap { $0 }
    }

    /// 悬停看的全名单,一行一件
    static func hint(_ items: [Item]) -> String { items.map(\.fullName).joined(separator: "\n") }

    private static func names(_ items: [Item]) -> String {
        items.prefix(namedLimit).map(\.name).joined(separator: "、") + (items.count > namedLimit ? "…" : "")
    }

    private static func item(_ entry: ChatFeed.TaskEntry) -> Item {
        let full = fullName(entry)
        return Item(id: entry.taskID, stage: entry.stage, name: clipped(full), fullName: full)
    }

    /// 任务的名字:说明的第一句,去掉控制字符、空白并成一个、限长,别把卡撑高
    static func name(_ entry: ChatFeed.TaskEntry) -> String { clipped(fullName(entry)) }

    private static func clipped(_ full: String) -> String {
        full.count > nameLimit ? full.prefix(nameLimit - 1) + "…" : full
    }

    /// 悬停看的那一份:说明只看前 `sourceLimit` 个标量(说明能有十万字,先截再清洗)
    static func fullName(_ entry: ChatFeed.TaskEntry) -> String {
        var head = entry
        head.instruction = String(String.UnicodeScalarView(entry.instruction.unicodeScalars.prefix(sourceLimit)))
        let folded = visible(TaskPanelLayout.title(head)).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return folded.unicodeScalars.allSatisfy(EventInputLabel.isInvisible) ? entry.kind ?? "任务" : folded
    }

    /// 去掉看不见的码点(零宽、标签、私用区、改书写方向的记号,判法同 `EventInputLabel.isInvisible`),空白与控制字符当空格;
    /// 附加符号、变体选择符与连接符 U+200C / U+200D(表情合字靠它)是字的一部分,留着,但连着的最多 `markLimit` 个
    private static func visible(_ text: String) -> String {
        var kept = String.UnicodeScalarView()
        var marks = 0
        for scalar in text.unicodeScalars {
            let properties = scalar.properties
            if properties.isWhitespace || properties.generalCategory == .control {
                kept.append(" ")
                marks = 0
            } else if properties.generalCategory == .nonspacingMark || properties.generalCategory == .enclosingMark
                || scalar == "\u{200C}" || scalar == "\u{200D}" {
                marks += 1
                if marks <= markLimit { kept.append(scalar) }
            } else if !EventInputLabel.isInvisible(scalar) {
                kept.append(scalar)
                marks = 0
            }
        }
        return String(kept)
    }
}
