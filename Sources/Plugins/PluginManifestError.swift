import Foundation

/// 清单为什么装不了。`message` 直接给用户看(设计 b.5)
public enum PluginManifestError: Error, Equatable, Sendable {
    case noPlugin
    case collection([String])
    case unreadable(file: String, line: Int, reason: String)
    case invalidName(String)
    case parameter(key: String, reason: String)
    case undefinedParameter(String)
    case unknownServiceField(service: String, field: String)
    case unknownActionField(action: String, field: String)
    case actionName(service: String, action: String)
    case duplicateAction(String)
    case actionSchema(String)
    case actionPermission(String)
    case actionAnswers(String)
    case pathOutside(String)
    case pathNotRelative(String)
    case nothingUsable([String])
    case unsupportedTransport(server: String, kind: String)
    case headersHelper(server: String)
    /// 文件在,但太大、没权限或指到目录外
    case unopenable(String)
    case controlCharacters(String)
    /// 形状不对:哪里、为什么
    case malformed(place: String, reason: String)

    /// 文案里会带清单里的字段名与路径,一律先去掉控制字符
    public var message: String {
        PluginText.line(rawMessage)
    }

    private var rawMessage: String {
        switch self {
        case .noPlugin:
            "这里没有插件:找不到 .claude-plugin/plugin.json,也没有 .mcp.json。"
        case let .collection(folders):
            "这个仓库是插件合集,没有单独的插件。选一个装:\(folders.joined(separator: "、"))。"
        case let .unreadable(file, line, reason):
            "\(file) 读不出(第 \(line) 行附近:\(reason))。"
        case let .invalidName(name):
            "插件名「\(name)」不能用:只能是小写字母、数字和连字符,最多 32 个字。"
        case let .parameter(key, reason):
            "参数「\(key)」写错了:\(reason)。"
        case let .undefinedParameter(key):
            "清单里用了 ${user_config.\(key)},但没有定义这个参数。"
        case let .unknownServiceField(service, field):
            "services.\(service) 里有不认识的字段「\(field)」,只能写 command、args、env、actions。"
        case let .unknownActionField(action, field):
            "动作「\(action)」里有不认识的字段「\(field)」,只能写 name、description、inputSchema、permission、answers。"
        case let .actionName(service, action):
            "services.\(service) 的动作「\(action)」不能用:名字只能是字母、数字、下划线和连字符。"
        case let .duplicateAction(action):
            "动作「\(action)」写了两次。"
        case let .actionSchema(action):
            "动作「\(action)」的 inputSchema 不是对象。"
        case let .actionPermission(action):
            "动作「\(action)」的 permission 只能写 ask、deny 或 allow。"
        case let .actionAnswers(action):
            "动作「\(action)」的 answers 只能写 true 或 false。"
        case let .pathOutside(path):
            "「\(path)」指到插件目录外面了,不能装。"
        case let .pathNotRelative(path):
            "「\(path)」要写成 ./ 开头的路径。"
        case let .nothingUsable(parts):
            parts.isEmpty ? "这个插件里没有 Vela 能用的东西。" : "这个插件里没有 Vela 能用的东西:只有 \(parts.joined(separator: "、"))。"
        case let .unsupportedTransport(server, kind):
            "服务「\(server)」用的是 \(kind) 连接,Vela 只支持 HTTP 和本地进程。这个服务用不了。"
        case let .headersHelper(server):
            "服务「\(server)」的请求头要跑一条命令来取(headersHelper),Vela 不支持。这个服务用不了。"
        case let .unopenable(path):
            "「\(path)」在,但读不了(超过 1 MiB、没有权限,或指到插件目录外面了)。"
        case let .controlCharacters(place):
            "\(place)里有控制字符或双向文字控制符,不能装。"
        case let .malformed(place, reason):
            "\(place) 写错了:\(reason)。"
        }
    }
}
