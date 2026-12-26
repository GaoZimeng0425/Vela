import AgentCore
import CryptoKit
import Foundation
import MCPServer
import Plugins

/// 「始终允许」里 MCP 工具与插件动作的同意,是对那一份定义给的(ADR-0025 第 9 节):定义变了,同名的可能已是另一个东西。
/// 指纹随清单存盘,退出后改、再启动也认得出。只存哈希:定义里可能有令牌
enum ConsentDefinitions {
    private static let mcpPrefix = "mcp-tool:"
    private static let pluginPrefix = "mcp-tool:plugin_"

    @discardableResult
    static func reconcile(servers: [MCPServerConfig], in permissions: PermissionState) -> PermissionState.Reconciliation {
        let now = servers.map { ("\(mcpPrefix)\($0.name)/", fingerprint(of: $0)) }
        return permissions.reconcile(definitions: Dictionary(now) { _, last in last }) { key in
            key.hasPrefix(mcpPrefix) && !key.hasPrefix(pluginPrefix)
        }
    }

    static func prefix(plugin: String) -> String { "\(pluginPrefix)\(plugin)/" }

    @discardableResult
    static func reconcile(plugins: [InstalledPlugin], in permissions: PermissionState) -> PermissionState.Reconciliation {
        let now = plugins.map { (prefix(plugin: $0.name), fingerprint(of: $0)) }
        return permissions.reconcile(definitions: Dictionary(now) { _, last in last }) { $0.hasPrefix(pluginPrefix) }
    }

    /// 连到哪、起什么、带什么;启动等多久不算换了一个东西
    private static func fingerprint(of server: MCPServerConfig) -> String {
        switch server.transport {
        case .stdio(let command, let args, let env):
            hash(["command": command, "args": args, "env": env])
        case .http(let url, let headers):
            hash(["url": url.absoluteString, "headers": headers])
        }
    }

    /// 清单里写的进程与动作、参数默认值、装它时记下的来源。代进本机环境变量之前的样子:PATH 变了不算;
    /// 开关与用户填的参数值也不算:GitHub 插件的代码就在 ~/.vela/plugins/<名>/code,沙箱没封、指纹里没有代码内容,
    /// 能改 state.json 的直接改代码同意照样留着。代价:在 Vela 外面改了参数,直接允许留着、不提示
    static func fingerprint(of plugin: InstalledPlugin) -> String {
        let services = (plugin.manifest?.services ?? []).map { service -> [String: Any] in
            let actions = service.actions.map { action -> [String: Any] in
                let schema = try? JSONSerialization.jsonObject(with: action.inputSchema, options: .fragmentsAllowed)
                return ["name": action.name, "summary": action.summary, "schema": schema ?? NSNull(),
                        "answers": action.answers, "permission": action.suggested?.rawValue ?? ""]
            }
            return ["name": service.name, "command": service.command, "args": service.arguments,
                    "env": service.environment, "actions": actions]
        }
        return hash([
            // 认可命令时的那份指纹,含用到的参数的默认值:要重新看的,同意也不算数了
            "approval": plugin.manifest?.fingerprint ?? "",
            "source": plugin.record.map { String(describing: $0.source) } ?? "",
            "services": services, "problem": plugin.problem ?? "",
        ])
    }

    private static func hash(_ definition: [String: Any]) -> String {
        // 都是字符串、数、数组与字典,编得出;万一编不出给个每次不同的值,宁可再问
        let data = (try? JSONSerialization.data(withJSONObject: definition, options: .sortedKeys))
            ?? Data(UUID().uuidString.utf8)
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
