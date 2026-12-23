import AgentCore
import Session

/// 折叠组里的工具调用再合组(照 ZCode 的 conversationAssistantWorkItems):连着的工具行不分类别并成一组,两行起;
/// 中间的文字断组(任务卡与提示行在 `ChatTurns` 那一层就把过程隔成了两段)。只有一行的不成组。
/// 组闭没闭合只看它后面还会不会接着长,不看里面的工具跑没跑完:两步之间模型在想的那一会儿不该闪成统计
enum ChatToolGroups {
    enum Item: Equatable {
        case row(ChatFeed.Message)
        case group(messages: [ChatFeed.Message], categories: [ChatToolCategory], closed: Bool)
        var id: String {
            switch self {
            case .row(let message): "row-\(message.id)"
            case .group(let messages, _, _): "group-\(messages.first?.id ?? 0)"
            }
        }
    }

    /// `openEnd`:这一段在列表的末尾、还在跑(`ChatTurns.Turn.isOpenEnd`),末尾那一组还没闭合
    static func items(in messages: [ChatFeed.Message], openEnd: Bool = false) -> [Item] {
        var items: [Item] = []
        var pending: [ChatFeed.Message] = []
        var categories: [ChatToolCategory] = []
        func flush(closed: Bool) {
            if pending.count >= 2 {
                items.append(.group(messages: pending, categories: categories, closed: closed))
            } else {
                items.append(contentsOf: pending.map(Item.row))
            }
            pending = []
            categories = []
        }
        for message in messages {
            guard case .tool(_, let name, _, _) = message.kind else {
                flush(closed: true)
                items.append(.row(message))
                continue
            }
            pending.append(message)
            categories.append(ChatToolCategory.of(toolName: name))
        }
        flush(closed: !openEnd)
        return items
    }

    /// 组头写什么:没闭合时是最近一步的「动作 说明」(在跑的那一步,没有在跑的就是末尾那一步),闭合后是统计
    static func header(of messages: [ChatFeed.Message], categories: [ChatToolCategory], closed: Bool) -> String {
        let latest = messages.last { if case .tool(_, _, _, .running) = $0.kind { true } else { false } } ?? messages.last
        guard !closed, case .tool(_, let name, let summary, _)? = latest?.kind else { return ChatToolCategory.summary(of: categories) }
        return summary.isEmpty ? ToolActivity.action(of: name) : "\(ToolActivity.action(of: name)) \(summary)"
    }
}

/// 工具调用的归类(照 ZCode 的 explore / run / change / session 四类,换成 Vela 主 Agent 的工具名)
enum ChatToolCategory: Equatable {
    /// 翻记录
    case lookUp
    /// 派活、停止任务
    case task
    /// 记下来
    case note
    /// 认不出类别的(MCP 等)
    case other

    static func of(toolName: String) -> ChatToolCategory {
        switch toolName {
        case MainAgentTools.searchToolName: .lookUp
        case TaskDispatchReceipt.toolName, MainAgentTools.stopToolName: .task
        case MainAgentTools.saveToolName: .note
        default: .other
        }
    }

    /// 一组里排在前面的那一类(任务 > 记下 > 查阅 > 其他):窗口组头的图标与手机端 `ToolGroup.icon` 同一取舍
    static func leadingCategory(for categories: some Sequence<ChatToolCategory>) -> ChatToolCategory {
        [ChatToolCategory.task, .note, .lookUp].first { categories.contains($0) } ?? .other
    }

    /// 组头左边的图标
    static func symbol(for categories: some Sequence<ChatToolCategory>) -> String { leadingCategory(for: categories).symbol }

    var symbol: String {
        switch self {
        case .lookUp: "magnifyingglass"
        case .task: "checklist"
        case .note: "square.and.pencil"
        case .other: "wrench.and.screwdriver"
        }
    }

    /// 闭合的组的统计:「已查阅 3 项,已调用工具 1 次」
    static func summary(of categories: [ChatToolCategory]) -> String {
        [ChatToolCategory.lookUp, .task, .note, .other].compactMap { category -> String? in
            let count = categories.filter { $0 == category }.count
            return count > 0 ? "已\(category.verb) \(count) \(category.unit)" : nil
        }.joined(separator: ",")
    }

    private var verb: String {
        switch self {
        case .lookUp: "查阅"
        case .task: "操作任务"
        case .note: "记下"
        case .other: "调用工具"
        }
    }

    /// 数量后面的量词
    private var unit: String {
        switch self {
        case .lookUp: "项"
        case .task, .other: "次"
        case .note: "条"
        }
    }
}
