import AgentCore
import Session

/// 折叠组里的工具调用再合组(照 ZCode 的 conversationAssistantWorkItems):连着的工具行不分类别并成一组,两行起;
/// 中间的文字断组(任务卡与提示行在 `ChatTurns` 那一层就把过程隔成了两段)。只有一行的不成组。
/// 后面还会接着长、或里面还有一步在跑的组没闭合;只看跑没跑完不够:两步之间模型在想的那一会儿不该闪成统计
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

        /// 工具行或工具组;别的是消息
        var isTool: Bool {
            switch self {
            case .row(let message): ActivityText(tool: message.kind) != nil
            case .group: true
            }
        }
    }

    /// `openEnd`:这一段末尾那一组还没闭合(`ChatTurns.Turn.isOpenEnd`)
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

    /// 最近一步:在跑的那一步,没有在跑的就是末尾那一步。没闭合的组头写它
    static func latest(in messages: [ChatFeed.Message]) -> ChatFeed.Message? {
        messages.last { if case .tool(_, _, _, .running) = $0.kind { true } else { false } } ?? messages.last
    }

    /// 读屏念的组头:写着什么、还在不在做、展开没有
    static func spoken(_ header: String, closed: Bool, open: Bool) -> String {
        "\(header),\(closed ? "已结束" : "进行中"),\(open ? "已展开" : "已收起")"
    }

    /// 手机的组头写什么:没闭合时是最近一步的「动作 说明」,闭合后是统计。Mac 的组头另有写法(`ToolGroup`)
    static func header(of messages: [ChatFeed.Message], categories: [ChatToolCategory], closed: Bool) -> String {
        guard !closed, case .tool(_, let name, let summary, _)? = latest(in: messages)?.kind else { return ChatToolCategory.summary(of: categories) }
        return summary.isEmpty ? ToolActivity.action(of: name) : "\(ToolActivity.action(of: name)) \(summary)"
    }
}

/// 一串步骤的统计:「已执行 10 命令,1 条未执行」。没跑就被拦下的不算进「已执行」。对话里的组头与任务卡标题下那一行共用
struct ActivityStats: Equatable {
    let text: String
    let symbol: String

    /// `running`:还会接着长,不写「已」
    init(_ all: [ActivityText], running: Bool) {
        // 等待记录不是一次操作,不进统计
        let steps = all.filter { $0.tool != ToolActivity.waitStep }
        let blocked = steps.filter { $0.phase == .refused }.count
        let counted = ChatToolCategory.summary(of: steps.filter { $0.phase != .refused }.map(\.category), running: running)
        text = [counted, blocked > 0 ? "\(blocked) 条\(ToolActivity.refused)" : ""].filter { !$0.isEmpty }.joined(separator: ",")
        symbol = ChatToolCategory.symbol(for: steps.map(\.category))
    }
}

extension ChatFeed.Message {
    /// 工具调用那一行的调用 id:点开时按它在会话记录里找
    var toolCallID: String? {
        if case .tool(let callID, _, _, _) = kind { return callID }
        return nil
    }
}

extension ActivityText {
    var category: ChatToolCategory { ChatToolCategory.of(toolName: tool) }
}

/// 工具调用的归类(照 ZCode 的 explore / run / change / session 四类,换成 Vela 的工具名)
enum ChatToolCategory: Equatable {
    /// 只看不动:看屏幕、读图、查应用、找控件、翻记录、读技能
    case lookUp
    /// 跑命令与操作电脑
    case run
    /// 派活、停止任务
    case task
    /// 改长期记忆(旧对话里的「记下」也算)
    case note
    /// 认不出类别的(MCP 等)
    case other

    static func of(toolName: String) -> ChatToolCategory {
        switch toolName {
        case MainAgentTools.searchToolName, "look", "read_image", "list_apps", "find_control", "load_skill", ToolLoading.toolName,
             "web_search", "web_fetch", "read_file", "search_files": .lookUp
        case "run_script", "wait_script", "stop_script", "run_shortcut", "open_app", "quit_app", "click", "type_text", "press_key", "scroll",
             "edit_file", "delete_file", "move_file": .run
        case TaskDispatchReceipt.toolName, ToolActivity.noticeStep, ToolActivity.waitStep, MainAgentTools.stopToolName: .task
        case MainAgentTools.memoryToolName, "save_note": .note
        default: .other
        }
    }

    /// 一组里排在前面的那一类(任务 > 记下 > 执行 > 查阅 > 其他):窗口组头的图标与手机端 `ToolGroup.icon` 同一取舍
    static func leadingCategory(for categories: some Sequence<ChatToolCategory>) -> ChatToolCategory {
        [ChatToolCategory.task, .note, .run, .lookUp].first { categories.contains($0) } ?? .other
    }

    /// 组头左边的图标
    static func symbol(for categories: some Sequence<ChatToolCategory>) -> String { leadingCategory(for: categories).symbol }

    var symbol: String {
        switch self {
        case .lookUp: "magnifyingglass"
        case .run: "terminal"
        case .task: "checklist"
        case .note: "square.and.pencil"
        case .other: "wrench.and.screwdriver"
        }
    }

    /// 一组的统计:「已查阅 3 项,已执行 2 命令」;还在跑的不写「已」
    static func summary(of categories: [ChatToolCategory], running: Bool = false) -> String {
        [ChatToolCategory.lookUp, .run, .task, .note, .other].compactMap { category -> String? in
            let count = categories.filter { $0 == category }.count
            return count > 0 ? "\(running ? "" : "已")\(category.verb) \(count) \(category.unit)" : nil
        }.joined(separator: ",")
    }

    private var verb: String {
        switch self {
        case .lookUp: "查阅"
        case .run: "执行"
        case .task: "操作任务"
        case .note: "记下"
        case .other: "调用工具"
        }
    }

    /// 数量后面的量词
    private var unit: String {
        switch self {
        case .lookUp: "项"
        case .run: "命令"
        case .task, .other: "次"
        case .note: "条"
        }
    }
}
