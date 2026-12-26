import AgentCore
import EventCore
import Foundation
import MCPServer
import Plugins
import Session

/// 一个开着的插件里的一个动作
struct PluginActionEntry: Sendable, Equatable {
    let process: PluginProcessID
    let action: PluginAction
    /// 清单里给模型看的字(动作说明与参数结构里的键、值),清洗过的
    let summary: String
    let inputSchema: Data

    init(process: PluginProcessID, action: PluginAction) {
        self.process = process
        self.action = action
        summary = Self.shown(action.summary)
        let schema = try? JSONDecoder().decode(JSON.self, from: action.inputSchema)
        inputSchema = schema.flatMap { try? JSONEncoder().encode($0.mappingStrings(keys: true, Self.shown)) } ?? Data("{}".utf8)
    }

    /// 清单也是外来文字,另外去掉看不见的字
    private static func shown(_ text: String) -> String {
        let visible = text.unicodeScalars.filter {
            $0.properties.generalCategory != .format && !$0.properties.isDefaultIgnorableCodePoint
        }
        return EntryEventText.foreign(String(String.UnicodeScalarView(visible)))
    }

    var toolName: String {
        MCPToolName.make(server: "plugin_" + process.plugin, tool: action.name)
    }
}

/// 清单里的动作变成 agent 的工具(设计 d.6):调用时发事件,插件收下就返回,不等做完。
/// 目录在拿的那一刻现算:开关插件,下一轮、下一件任务换上。
struct PluginActionTools: ToolExecuting {
    static let handedOver = "调用只是把事交给插件,不等它做完。返回「交给插件了」时还没有结果:这时只能说交给插件了,不要说已经发出或做好。没做成会另外告诉你原因。"
    static let asking = "调用只是把问题交给插件。查到的内容会另外送来、叫醒你;现在还没有,说一句在查什么就收口,不要编,不要反复调。"

    let caller: PluginCaller
    let actions: @Sendable () -> [PluginActionEntry]
    let ledger: PluginActionLedger
    /// 叫它的那个 agent 此刻的产出句柄
    let handle: @MainActor @Sendable () -> EmitHandle?
    /// 问出去了一件要等回话的(干活 Agent 等到内容再收口);没发出去的再说一声 false
    var asked: @MainActor @Sendable (_ number: String, _ waiting: Bool) -> Void = { _, _ in }

    /// 一个参数的说明、一个插件的工具说明加起来的上限,按 UTF-8 字节(约 500、48000 个汉字)
    static let parameterLimit = 1_500
    static let catalogLimit = 144_000

    var specs: [ToolSpec] { actions().map(Self.spec) }

    /// 每个插件各算各的额度,按清单里的先后装,装不下的不给 agent。返回留下的与每个插件没给的动作名
    static func fit(_ actions: [String: [PluginActionEntry]])
        -> (kept: [String: [PluginActionEntry]], omitted: [String: [String]]) {
        var kept: [String: [PluginActionEntry]] = [:]
        var omitted: [String: [String]] = [:]
        for (plugin, entries) in actions {
            var used = 0
            kept[plugin] = entries.filter { entry in
                let spec = Self.spec(entry)
                let size = spec.parameters.reduce(spec.description.utf8.count) {
                    $0 + $1.name.utf8.count + $1.description.utf8.count
                }
                guard used + size <= catalogLimit else {
                    omitted[plugin, default: []].append(entry.action.name)
                    return false
                }
                used += size
                return true
            }
        }
        return (kept, omitted)
    }

    private static func spec(_ entry: PluginActionEntry) -> ToolSpec {
        let base = schema(entry).spec
        let note = entry.action.answers ? asking : handedOver
        let parameters = base.parameters.map { parameter in
            let text = parameter.description
            let kept = text.utf8.count > parameterLimit ? ByteLimit.prefix(text, bytes: parameterLimit) + "…" : text
            return ToolParam(type: parameter.type, name: parameter.name, description: kept, required: parameter.required)
        }
        return ToolSpec(name: base.name, description: base.description + "\n" + note, parameters: parameters)
    }

    func execute(_ call: ToolCall) async throws -> ToolResult {
        guard let entry = actions().first(where: { $0.toolName == call.name }) else {
            return ToolResult(effect: .rejected, detail: "没有交出去:插件没开,或这个动作已经没有了。")
        }
        switch Self.schema(entry).arguments(for: call) {
        case .success(let arguments): return await send(entry, arguments)
        case .failure(.invalidArguments(let reason)): return .failure(reason)
        }
    }

    private static func schema(_ entry: PluginActionEntry) -> ActionSchema {
        ActionSchema(name: entry.toolName, description: entry.summary, schema: entry.inputSchema)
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
