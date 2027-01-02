import EventCore
import Foundation
import MCPServer
import Session

/// 派给外部编码 agent 的活在哪个目录里干(ADR-0072):派活工具的 `folder`,随派活事件走
enum ExternalFolder {
    static let key = "folder"
    static let description = "在哪个目录里干(绝对路径或 ~ 开头):派给 \(kinds.joined(separator: "、")) 时必填,别的不填"
    private static let kinds = AgentProfile.builtinWorkers.filter { $0.external != nil }.map(\.id)

    struct Problem: Error { let message: String }

    /// 写进派活事件正文的那一格;当场查,派出去才发现目录不对就白跑一趟
    static func body(_ folder: String?, kind: String) -> Result<[String: JSON], Problem> {
        guard kinds.contains(kind) else {
            return folder == nil ? .success([:]) : .failure(Problem(message: "\(kind) 用不上 folder,去掉再派;目录写进 instruction"))
        }
        guard let folder else { return .failure(Problem(message: "派给 \(kind) 要带 folder(在哪个目录里干,绝对路径)")) }
        guard let url = ExternalAgentRunner.folder(folder) else {
            return .failure(Problem(message: "folder 要是已有的目录,写绝对路径或 ~ 开头:\(folder)"))
        }
        return .success([key: .string(url.path)])
    }
}

/// 外部 agent 在事件表里的那几行:出厂表带着;早于它们的 routes.json 没提到的,由初始化迁移与设置页「补齐」写进去,
/// 提了就照写的来(同插件,`PluginRoutes`)
enum ExternalAgentRoutes {
    static func completing(_ table: RouteTable) -> RouteTable {
        let main = TaskRouteRules.mainNodeID
        guard let mainNode = table.nodes[main] else { return table }
        let missing = AgentProfile.builtinWorkers.filter { $0.external != nil }.map(\.id).filter { id in
            table.nodes[id] == nil && !table.routes.contains { $0.to == id || $0.from.hasPrefix("task.\(id)") }
        }
        let added = BuiltinRoutes.taskTable(workers: missing)
        let sent = missing.flatMap(TaskRouteRules.taskTypes(of:)).filter { table.declares(node: main, produces: $0) != true }
        var nodes = table.nodes.merging(added.nodes.filter { missing.contains($0.key) }) { mine, _ in mine }
        nodes[main] = NodeDeclaration(consumes: mainNode.consumes, produces: mainNode.produces + sent)
        return RouteTable(nodes: nodes, routes: table.routes + added.routes.filter { missing.contains($0.to) })
    }
}

extension ExternalAgentRunner {
    /// 在登录 shell 的 PATH 里找;环境变量照 Vela 自己的给(它要读自己的登录状态与配置),PATH 换成登录 shell 的
    static let locateInShell: Locate = { command in
        var environment = ProcessInfo.processInfo.environment
        guard let path = try? await LoginShellPath.shared.resolve(command, environment: environment) else { return nil }
        environment["PATH"] = await LoginShellPath.shared.path(inheriting: environment)
        return (path, environment)
    }
}
