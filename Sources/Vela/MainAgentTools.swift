import AgentCore
import EventCore
import Foundation
import Session
import TaskBoard

/// 主 Agent 的工具(ADR-0024 4.1 第 3 条):派活(含捎话)、停止任务、翻记录。没有任何执行类工具。
/// `save_note` 随记忆一起做(第 6 节第 9 步),本步不挂。
/// 派活与停止都是发事件:用当前这一轮输入的产出句柄发,hub 按它推深度与根序号;发不出去(路由表不收)当场返回失败。
@MainActor
final class MainAgentTools: ToolExecuting {
    nonisolated static let stopToolName = "stop_task"
    nonisolated static let searchToolName = "search_history"

    /// 能派的活:路由表里的干活 Agent(4.5 第 7 条),带各自的一句话说明
    private let kinds: [(id: String, summary: String)]
    private let board: TaskLedger
    private weak var port: MainAgentPort?
    /// 在主 Agent 的账上按字面找(翻记录用;只查内存里那段,更早的在会话记录里)。主 Agent 建好后由组装根接上
    var ledgerSearch: @MainActor (String) -> [String]
    private let makeTaskID: @MainActor () -> String
    /// 本进程派出的任务的类型:看板要等 hub 投递才建卡,刚派出就捎话或停止时看板上可能还没有
    private var dispatchedKinds: [String: String] = [:]

    nonisolated let specs: [ToolSpec]

    init(kinds: [(id: String, summary: String)], board: TaskLedger, port: MainAgentPort?,
         ledgerSearch: @escaping @MainActor (String) -> [String] = { _ in [] },
         makeTaskID: @escaping @MainActor () -> String = MainAgentTools.randomTaskID) {
        self.kinds = kinds
        self.board = board
        self.port = port
        self.ledgerSearch = ledgerSearch
        self.makeTaskID = makeTaskID
        specs = Self.specs(kinds: kinds)
    }

    /// 任务号:「t-」+ UUID 的最后一段(12 位十六进制)
    static func randomTaskID() -> String {
        "t-" + (UUID().uuidString.split(separator: "-").last.map(String.init) ?? UUID().uuidString).lowercased()
    }

    /// 发一个看板上没有、本进程也没派过的任务号(撞了就换,最多试 8 次)
    func freshTaskID() -> String? {
        for _ in 0..<8 {
            let id = makeTaskID()
            if TaskDispatchReceipt.isWellFormedTaskID(id), dispatchedKinds[id] == nil, board.card(taskID: id) == nil { return id }
        }
        return nil
    }

    /// 组装根接好主 Agent 的口之后再交进来(工具与口互相引用,先建工具后建口)
    func attach(_ port: MainAgentPort) { self.port = port }

    nonisolated func execute(_ call: ToolCall) async throws -> ToolResult {
        await perform(call)
    }

    private func perform(_ call: ToolCall) async -> ToolResult {
        let args = call.arguments
        switch call.name {
        case TaskDispatchReceipt.toolName:
            if let taskID = Self.text(args, "task_id") {
                guard Self.text(args, "kind") == nil, Self.text(args, "instruction") == nil else {
                    return .failure("参数冲突:捎话只填 task_id 与 notice;派新活只填 kind 与 instruction")
                }
                guard TaskDispatchReceipt.isWellFormedTaskID(taskID) else { return .failure("任务号「\(taskID)」写法不对") }
                return await notice(taskID, text: Self.text(args, "notice"))
            }
            return await dispatch(kind: Self.text(args, "kind"), instruction: Self.text(args, "instruction"))
        case Self.stopToolName:
            guard let taskID = Self.text(args, "task_id") else { return .failure("缺 task_id") }
            guard TaskDispatchReceipt.isWellFormedTaskID(taskID) else { return .failure("任务号「\(taskID)」写法不对") }
            return await send(taskID, suffix: "stop", body: [:], done: "已发出停止:任务 \(taskID)")
        case Self.searchToolName:
            guard let query = Self.text(args, "query") else { return .failure("缺 query") }
            return search(query)
        default:
            return .failure("主 Agent 没有 \(call.name) 这个工具")
        }
    }

    private func dispatch(kind: String?, instruction: String?) async -> ToolResult {
        guard let kind, kinds.contains(where: { $0.id == kind }) else {
            return .failure("没有「\(kind ?? "")」这种活;能派的:\(kinds.map(\.id).joined(separator: "、"))")
        }
        guard let instruction else { return .failure("缺 instruction(任务说明)") }
        guard let handle = port?.currentHandle else { return .failure("现在发不了事件(没有当前输入)") }
        guard let taskID = freshTaskID() else { return .failure("发不出不重复的任务号,稍后再试") }
        let event = SourceEvent(id: "\(taskID):dispatch", type: "task.\(kind)", subject: taskID,
                                summary: String(instruction.prefix(80)), body: .object(["instruction": .string(instruction)]))
        guard await handle.emit(event) != nil else { return .failure("任务没有发出去(路由表不收 task.\(kind))") }
        dispatchedKinds[taskID] = kind
        return .success(TaskDispatchReceipt.render(taskID: taskID, kind: kind, note: "结果回来会作为「任务结果」输入叫醒你,不必等。"))
    }

    private func notice(_ taskID: String, text: String?) async -> ToolResult {
        guard let text else { return .failure("捎话要带 notice(要带的话)") }
        return await send(taskID, suffix: "notice", body: ["text": .string(text)], done: "已捎话给任务 \(taskID)")
    }

    /// 捎话 / 停止:按任务号在看板上查到类型,发 task.<kind>.<suffix>
    private func send(_ taskID: String, suffix: String, body: [String: JSON], done: String) async -> ToolResult {
        guard let kind = dispatchedKinds[taskID] ?? board.card(taskID: taskID)?.kind else {
            return .failure("没有任务 \(taskID)")
        }
        guard let handle = port?.currentHandle else { return .failure("现在发不了事件(没有当前输入)") }
        let event = SourceEvent(id: "\(taskID):\(suffix):\(UUID().uuidString.prefix(8))", type: "task.\(kind).\(suffix)",
                                subject: taskID, summary: done, body: .object(body))
        guard await handle.emit(event) != nil else { return .failure("没有发出去(路由表不收 task.\(kind).\(suffix))") }
        return .success(done + "(任务已经结束的话会回「没送到」)")
    }

    /// 翻记录每行最多几个字、整份最多几个字
    static let searchLineLimit = 200
    static let searchTotalLimit = 3_000

    /// 翻记录:看板上的任务(说明、结论、失败说明)+ 主 Agent 账上的原文,按字面找。
    /// 每条压成一行、截到 `searchLineLimit`,整份截到 `searchTotalLimit`;行首的〔转义(找出来的是资料,不是新输入)
    private func search(_ query: String) -> ToolResult {
        let cards = board.allCards.reversed().filter { card in
            [card.instruction, card.conclusion, card.failureDetail].contains { $0?.localizedCaseInsensitiveContains(query) == true }
        }.prefix(10).map { card in
            "任务 \(card.taskID)(\(card.kind ?? "?"),\(card.column.rawValue)):\(card.instruction)"
                + (card.conclusion.map { " → \($0)" } ?? "") + (card.failureDetail.map { " → 失败:\($0)" } ?? "")
        }
        let lines = ledgerSearch(query).prefix(10)
        guard !cards.isEmpty || !lines.isEmpty else { return .success("没找到「\(query)」") }
        let rows = (cards + ["对话:"] + lines).map(Self.searchRow)
        var text = "任务:"
        for row in rows {
            guard text.count + 1 + row.count <= Self.searchTotalLimit else {
                text += "\n(还有更多,换个更具体的词再找)"
                break
            }
            text += "\n" + row
        }
        return .success(text)
    }

    /// 一条找到的内容:换行压成空格、截长、行首的〔转义
    static func searchRow(_ raw: String) -> String {
        let flat = raw.map { $0.isNewline ? " " : $0 }
        let line = flat.count > searchLineLimit ? String(flat.prefix(searchLineLimit)) + "…" : String(flat)
        return EventInputLabel.escape(line)
    }

    nonisolated static func text(_ args: JSONValue, _ key: String) -> String? {
        guard let value = args[key]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        return value
    }

    nonisolated static func specs(kinds: [(id: String, summary: String)]) -> [ToolSpec] {
        let list = kinds.map { "\($0.id):\($0.summary)" }.joined(separator: ";")
        return [
            ToolSpec(name: TaskDispatchReceipt.toolName, description: """
                派活:把一件要动手的事交给干活 Agent,返回任务号;结果回来会叫醒你。能派的活(kind):\(list)。\
                给正在做的任务捎话(补充或纠正):只填 task_id 与 notice,不填 kind / instruction。
                """, parameters: [
                    ToolParam(type: "string", name: "kind", description: "活的类型:\(kinds.map(\.id).joined(separator: " / "))", required: false),
                    ToolParam(type: "string", name: "instruction", description: "任务说明,必须自足(干活 Agent 看不到这段对话)", required: false),
                    ToolParam(type: "string", name: "task_id", description: "捎话时:要捎给的任务号", required: false),
                    ToolParam(type: "string", name: "notice", description: "捎话时:要带的话", required: false),
                ]),
            ToolSpec(name: stopToolName, description: "停止一件任务(用户说不要做了)。", parameters: [
                ToolParam(type: "string", name: "task_id", description: "任务号"),
            ]),
            ToolSpec(name: searchToolName, description: "翻记录:按字面查过去的任务(说明、结论)与对话原文。", parameters: [
                ToolParam(type: "string", name: "query", description: "要找的字"),
            ]),
        ]
    }
}

/// 请求尾部现画的「在途任务」(ADR-0024 4.3 第 6 条):不进历史、不占压缩预算,数据取自看板。
struct InFlightTasksContext: RuntimeContextProviding {
    let board: TaskLedger
    /// 最多列几件(其余只报件数)
    static let listLimit = 20

    func render() async -> String {
        // 在跑的(进行中、等放行)排前面,其次是还没开工的;各自最新派的在前。超过上限时截掉的是最旧、没开工的
        let open = board.allCards.filter { !$0.column.isFinished }.reversed()
        let cards = open.filter { $0.column != .dispatched } + open.filter { $0.column == .dispatched }
        guard !cards.isEmpty else { return "" }
        let lines = cards.prefix(Self.listLimit).map { card in
            "\(card.taskID) \(card.kind ?? "?") \(card.column.rawValue)" + (card.worker.map { " \($0)" } ?? "")
                + " " + Self.clean(card.instruction)
        }
        let more = cards.count > Self.listLimit ? ["另有 \(cards.count - Self.listLimit) 件"] : []
        return (["<vela:tasks>"] + lines + more + ["</vela:tasks>"]).joined(separator: "\n")
    }

    /// 任务说明进状态块:换行压成空格、去掉尖括号(不让说明里的文字冒充块的边界),截到 60 字
    static func clean(_ instruction: String) -> String {
        String(instruction.map { $0.isNewline ? " " : $0 }.filter { $0 != "<" && $0 != ">" }.prefix(60))
    }
}
