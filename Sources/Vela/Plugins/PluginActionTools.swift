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

    var specs: [ToolSpec] {
        actions().map { entry in
            let base = schema(entry).spec
            let note = entry.action.answers ? Self.asking : Self.handedOver
            return ToolSpec(name: base.name, description: base.description + "\n" + note, parameters: base.parameters)
        }
    }

    func execute(_ call: ToolCall) async throws -> ToolResult {
        guard let entry = actions().first(where: { $0.toolName == call.name }) else {
            return ToolResult(effect: .rejected, detail: "没有交出去:插件没开,或这个动作已经没有了。")
        }
        switch schema(entry).arguments(for: call) {
        case .success(let arguments): return await send(entry, arguments)
        case .failure(.invalidArguments(let reason)): return .failure(reason)
        }
    }

    private func schema(_ entry: PluginActionEntry) -> ActionSchema {
        ActionSchema(name: entry.toolName, description: entry.action.summary, schema: entry.action.inputSchema)
    }

    private func send(_ entry: PluginActionEntry, _ arguments: Data) async -> ToolResult {
        let plugin = entry.process.plugin
        let type = "action.\(plugin).\(entry.action.name)"
        let refused = { (reason: String) in ToolResult(effect: .rejected, detail: "没有交出去:\(reason)。") }
        guard let handle = await handle() else { return refused("现在发不了事件") }
        let failed = "outcome.failed.\(plugin).\(entry.action.name)"
        guard await handle.canDeliver(type: type, to: PluginRoutes.nodeID),
              await handle.delivers(type: failed, from: PluginRoutes.nodeID, to: handle.nodeID) else {
            return refused("路由表里没有插件动作的去路与回路")
        }
        let entered = await ledger.enter(process: entry.process, action: entry.action.name, answers: entry.action.answers,
                                         arguments: arguments, by: caller)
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
}
