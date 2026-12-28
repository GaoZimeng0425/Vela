import AgentCore
import EventCore
import Foundation
import MCPServer
import Plugins
import Session

/// send_event 与 list_events(ADR-0045):发事件给插件、查现在能发什么。插件收下就返回,不等做完。
/// 两个工具的说明固定不变(变了整段对话的缓存作废);能发什么在用的那一刻现算,开关插件当场生效
struct PluginEventTools: ToolExecuting {
    let caller: PluginCaller
    /// 这个 agent 挂着的插件里有装在机器上的:两个工具出不出现只看它,不看开没开
    let present: @Sendable () -> Bool
    /// 此刻能发的。清单、list_events、send_event 认的是同一份
    let actions: @Sendable () -> [PluginActionEntry]
    let ledger: PluginActionLedger
    /// 叫它的那个 agent 此刻的产出句柄
    let handle: @MainActor @Sendable () -> EmitHandle?
    var permissions: PermissionState?
    /// 问出去了一件要等回话的(干活 Agent 等到内容再收口);没发出去的再说一声 false
    var asked: @MainActor @Sendable (_ number: String, _ waiting: Bool) -> Void = { _, _ in }

    /// 拒的话里最多点这么多个能发的
    static let shownNames = 40

    static let sendSpec = ToolSpec(
        name: EventTools.send,
        description: "发一个事件给插件,让它做一件事。能发哪些见对话里的「插件清单」,参数怎么填用 \(EventTools.list) 查。"
            + "调用只是把事交给插件,不等它做完。返回「交给插件了」时还没有结果:这时只能说交给插件了,不要说已经发出或做好;"
            + "没做成会另外告诉你原因。要回话的事件,查到的内容会另外送来、叫醒你;现在还没有,说一句在查什么就收口,不要编,不要反复调。",
        parameters: [
            ToolParam(type: "string", name: "event", description: "插件.动作,照清单里写的,例如 slack.reply"),
            // 嵌套参数一律按文本发给模型(与 MCP 工具同一做法):不是每个模型服务都认嵌套的 object
            ToolParam(type: "string", name: "arguments", description: "这个事件的参数,写成一个 JSON 对象的文本;没有参数给 {}",
                      required: false),
        ])

    static let listSpec = ToolSpec(
        name: EventTools.list,
        description: "查现在能发哪些事件给插件:名字、说明、参数、要不要等回话、会不会问用户。"
            + "它列的是「能发什么」,不是「发生过什么」;过去的事用翻记录查。",
        parameters: [ToolParam(type: "string", name: "plugin", description: "只看这个插件的;不给就都列", required: false)],
        needsFreshObservation: false, runsConcurrently: true)

    var specs: [ToolSpec] { present() ? [Self.sendSpec, Self.listSpec] : [] }

    func refusalBeforeGate(_ call: ToolCall) async -> ToolResult? {
        guard call.name == EventTools.send, case .failure(let refusal) = prepared(call) else { return nil }
        return refusal.result
    }

    func execute(_ call: ToolCall) async throws -> ToolResult {
        switch call.name {
        case EventTools.list: return list(call)
        case EventTools.send:
            switch prepared(call) {
            case .success(let ready): return await send(ready.entry, ready.arguments)
            case .failure(let refusal): return refusal.result
            }
        default: return .failure("未知工具:\(call.name)")
        }
    }

    private struct Refusal: Error {
        let result: ToolResult
    }

    /// 这次要发的是哪一件、参数对好类型没有;发不出的说为什么
    private func prepared(_ call: ToolCall) -> Result<(entry: PluginActionEntry, arguments: Data), Refusal> {
        let refused = { (reason: String) in
            Result<(entry: PluginActionEntry, arguments: Data), Refusal>.failure(
                Refusal(result: ToolResult(effect: .rejected, detail: "没有交出去:\(reason)")))
        }
        let offered = actions()
        let written = call.string("event") ?? ""
        guard let entry = offered.first(where: { $0.event == written }) else {
            let name = AuthoredText.inline(EntryEventText.foreign(String(written.prefix(100))))
            return refused("现在发不了「\(name)」。\(Self.available(offered))")
        }
        let usage = "\n\(entry.event) 的写法:\n\(PluginActionCatalog.parameters(entry))"
        // 写在外面的参数会被当没给,事照样发出去
        if case .object(let fields) = call.arguments, !Set(fields.keys).isSubset(of: ["event", "arguments"]) {
            return refused("参数要放进 arguments。\(usage)")
        }
        let object: JSONValue
        switch PluginEvent.arguments(of: call) {
        case .success(let given): object = given
        case .failure(let problem): return refused("\(problem.reason)。\(usage)")
        }
        switch entry.schema.arguments(for: ToolCall(id: call.id, name: entry.event, arguments: object)) {
        case .success(let arguments): return .success((entry, arguments))
        // 原因里带着清单写的参数名
        case .failure(.invalidArguments(let reason)): return refused("\(AuthoredText.inline(reason))。\(usage)")
        }
    }

    private static func available(_ entries: [PluginActionEntry]) -> String {
        guard !entries.isEmpty else { return "现在一个能发的事件都没有。" }
        let names = entries.prefix(shownNames).map(\.event).joined(separator: "、")
        let rest = entries.count > shownNames ? " 等 \(entries.count) 个" : ""
        return "现在能发的:\(names)\(rest)(参数用 \(EventTools.list) 查)。"
    }

    private func list(_ call: ToolCall) -> ToolResult {
        let offered = actions()
        let plugin = call.string("plugin").flatMap { $0.isEmpty ? nil : $0 }
        let shown = plugin.map { name in offered.filter { $0.process.plugin == name } } ?? offered
        guard !shown.isEmpty else { return .success(Self.available(offered)) }
        let settings = permissions?.snapshot()
        return .success(PluginActionCatalog.listing(shown, named: plugin != nil) {
            PluginPermissions.asking(plugin: $0.process.plugin, action: $0.action.name, settings: settings)
        })
    }

    private func send(_ entry: PluginActionEntry, _ arguments: Data) async -> ToolResult {
        let plugin = entry.process.plugin
        let type = "action.\(plugin).\(entry.action.name)"
        let refused = { (reason: String) in ToolResult(effect: .rejected, detail: "没有交出去:\(reason)。") }
        guard let handle = await handle() else { return refused("现在发不了事件") }
        guard await routed(entry, type: type, handle: handle) else { return refused("路由表里没有插件动作的去路与回路") }
        let entered = await ledger.enter(process: entry.process, action: entry.action.name, answers: entry.action.answers,
                                         arguments: arguments, by: caller, watch: watch(entry))
        let number: String
        switch entered {
        case .success(let given): number = given
        case .failure(.tooMany): return refused("插件「\(plugin)」手上积了太多动作")
        case .failure(.duplicate(let same)):
            return ToolResult(effect: .refused, detail: "没有交出去:同样的一件(动作 \(same))刚交给插件,还没有结果。")
        }
        let event = SourceEvent(
            id: "action:\(number)", type: type, subject: number, summary: plugin,
            body: .object(["by": .string(caller.label),
                           "arguments": (try? JSONDecoder().decode(JSON.self, from: arguments)) ?? .null]))
        if entry.action.answers { await asked(number, true) }
        guard let sent = await handle.emit(event), await handle.wasRouted(sent, to: PluginRoutes.nodeID) else {
            await ledger.withdraw(number)
            if entry.action.answers { await asked(number, false) }
            return refused("事件没记下")
        }
        return .success("交给插件「\(plugin)」了(动作 \(number)),还没有结果。")
    }

    /// 去路,和要叫醒叫它的那一方的回路:要回话的两条都得通,不然在等的会一直等
    private func routed(_ entry: PluginActionEntry, type: String, handle: EmitHandle) async -> Bool {
        guard await handle.canDeliver(type: type, to: PluginRoutes.nodeID) else { return false }
        for kind in entry.action.answers ? ["failed", "answered"] : ["failed"] {
            let result = "outcome.\(kind).\(entry.process.plugin).\(entry.action.name)"
            guard await handle.delivers(type: result, from: PluginRoutes.nodeID, to: handle.nodeID) else { return false }
        }
        return true
    }

    private func watch(_ entry: PluginActionEntry) -> PluginCallerWatch {
        let (handle, asked, answers) = (handle, asked, entry.action.answers)
        return PluginCallerWatch(stillOpen: { handle() != nil }, lost: { if answers { asked($0, false) } })
    }
}
