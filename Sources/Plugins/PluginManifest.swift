import Foundation

/// 一个插件的清单,解析后的样子。还没代入真值
public struct PluginManifest: Sendable, Equatable {
    public let name: String
    /// 显示名:清单作者随便写的,只用在界面上,不给模型看
    public let title: String
    public let version: String?
    public let summary: String
    /// userConfig、channels 里的 userConfig,以及没声明的 ${变量};按清单里写的顺序,没声明的排在后面
    public let parameters: [PluginParameter]
    /// 普通常驻进程,连同它能做的动作
    public let services: [PluginProcessSpec]
    /// 现成的 MCP 服务,用到才连
    public let servers: [PluginServer]
    /// skill 目录,相对插件目录
    public let skills: [String]
    /// 清单里有、Vela 不做的
    public let unsupported: [String]
    /// 能装但有一部分用不了,写给装的人看
    public let notices: [String]
}

public struct PluginProcessSpec: Sendable, Equatable {
    public let name: String
    public let command: String
    public let arguments: [String]
    public let environment: [String: String]
    public let actions: [PluginAction]

    /// 安装页等处给人看的整条命令
    public var commandLine: String {
        PluginText.commandLine(command, arguments)
    }
}

extension PluginManifest {
    /// 全部服务给人看的字加起来最多这么多:再长,排在后面的命令就被顶出视野了
    static let shownLimit = 2000

    /// 打开之前给人看的,照清单原样写(这里没有用户的真值,也就不抹)。命令连同参数单独占第一行,前面放不进别的;
    /// 环境变量、用到的参数的默认值每个另起一行。命令里的换行显示成 ⏎,清单伪造不出这样的一行
    public func shownCommand(_ spec: PluginProcessSpec) -> String {
        let variables = spec.environment.sorted { $0.key < $1.key }
        let environment = variables.map { "环境变量 " + PluginText.commandLine("\($0.key)=\($0.value)", []) }
        let keys = PluginTemplate.keys(in: variables.map(\.value) + [spec.command] + spec.arguments)
        let written = Dictionary(parameters.map { ($0.key, $0.defaultValue?.text) }) { first, _ in first }
        let defaults = keys.compactMap { key -> String? in
            guard let text = written[key] ?? nil, !text.isEmpty else { return nil }
            return "\(PluginText.commandLine(key, [])) 没填时是:\(PluginText.commandLine(text, []))"
        }
        return ([spec.commandLine] + environment + defaults).joined(separator: "\n")
    }
}

extension PluginProcessSpec {
    /// 命令和命令行参数里引用到的参数名(环境变量里的不算)
    public var commandReferences: Set<String> {
        Set(PluginTemplate.keys(in: [command] + arguments))
    }
}

/// inputSchema 是 JSON 原文:这个模块不认识 MCP,变成工具是应用层的事
public struct PluginAction: Sendable, Equatable {
    public let name: String
    public let summary: String
    public let inputSchema: Data
    /// 结果要不要给 agent 看(清单里的 answers),没写就是 false
    public let answers: Bool
    /// 作者的建议(清单里的 permission)。allow 只用来显示
    public let suggested: PluginPermission?
}

/// 一个动作的权限。follow = 跟随对话窗口的权限档
public enum PluginPermission: String, Sendable, Codable {
    case follow, ask, allow, deny
}

public struct PluginServer: Sendable, Equatable {
    public enum Transport: Sendable, Equatable {
        case stdio(command: String, arguments: [String], environment: [String: String])
        case http(url: String, headers: [String: String])
    }

    public let name: String
    public let transport: Transport
    /// 本地进程给人看的整条命令;远程服务没有
    public var commandLine: String? {
        guard case let .stdio(command, arguments, _) = transport else { return nil }
        return PluginText.commandLine(command, arguments)
    }

    /// 清单里预先登记的登录应用;有的话 Vela 现在登录不了
    public let presetClientID: String?

    public init(name: String, transport: Transport, presetClientID: String? = nil) {
        self.name = name
        self.transport = transport
        self.presetClientID = presetClientID
    }
}
