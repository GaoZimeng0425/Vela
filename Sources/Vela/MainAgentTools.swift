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
         makeTaskID: @escaping @MainActor () -> String = { "t-" + UUID().uuidString.prefix(8).lowercased() }) {
        self.kinds = kinds
        self.board = board
        self.port = port
        self.ledgerSearch = ledgerSearch
        self.makeTaskID = makeTaskID
        specs = Self.specs(kinds: kinds)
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
        let taskID = makeTaskID()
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

    /// 翻记录:看板上的任务(说明、结论、失败说明)+ 主 Agent 账上的原文,按字面找
    private func search(_ query: String) -> ToolResult {
        let cards = board.allCards.reversed().filter { card in
            [card.instruction, card.conclusion, card.failureDetail].contains { $0?.localizedCaseInsensitiveContains(query) == true }
        }.prefix(10).map { card in
            "任务 \(card.taskID)(\(card.kind ?? "?"),\(card.column.rawValue)):\(card.instruction)"
                + (card.conclusion.map { " → \($0)" } ?? "") + (card.failureDetail.map { " → 失败:\($0)" } ?? "")
        }
        let lines = ledgerSearch(query).prefix(10)
        guard !cards.isEmpty || !lines.isEmpty else { return .success("没找到「\(query)」") }
        return .success((["任务:"] + cards + ["对话:"] + lines).joined(separator: "\n"))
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

    func render() async -> String {
        let cards = board.allCards.filter { !$0.column.isFinished }
        guard !cards.isEmpty else { return "" }
        let lines = cards.map { card in
            "\(card.taskID) \(card.kind ?? "?") \(card.column.rawValue)" + (card.worker.map { " \($0)" } ?? "")
                + " " + String(card.instruction.prefix(60))
        }
        return (["<vela:tasks>"] + lines + ["</vela:tasks>"]).joined(separator: "\n")
    }
}
