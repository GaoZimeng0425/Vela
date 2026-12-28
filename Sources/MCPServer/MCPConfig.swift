import AgentCore
import Foundation

/// 一份 MCP server 配置(`~/.vela/mcp.json`,ADR-0018 第 2 条;远程 HTTP 是 2026-12-17 加的)。
///
/// ```jsonc
/// {
///   "servers": [
///     { "name": "filesystem", "command": "npx",
///       "args": ["-y", "@modelcontextprotocol/server-filesystem", "~/Notes"], "env": { "KEY": "值" } },
///     { "name": "github", "url": "https://api.githubcopilot.com/mcp/",
///       "headers": { "Authorization": "Bearer ${GITHUB_TOKEN}" } }
///   ]
/// }
/// ```
/// 本地 server 写 `command`(一条命令,Vela 负责拉起进程、接管道);远程 server 写 `url`(走 SDK 自带的 Streamable HTTP
/// 传输)。两者只能写一个。名字:小写字母、数字、`-`、`_`,以字母或数字开头,最长 32,不许连续下划线。
/// 认不得的字段一律算错(同 triggers.json);有问题整份不采用。
public struct MCPConfig: Sendable, Equatable {
    /// 按名字排好的 server
    public var servers: [MCPServerConfig]

    /// 没有配置文件时的配置:一个 server 都没有
    public static let empty = MCPConfig()

    public init(servers: [MCPServerConfig] = []) {
        self.servers = servers
    }

    public func server(named name: String) -> MCPServerConfig? {
        servers.first { $0.name == name }
    }

    /// 解析一份配置文本;有任何问题返回问题清单(整份不采用;错处一次报全)
    public static func parse(_ data: Data) -> Result<MCPConfig, MCPConfigErrors> {
        let root: JSONValue
        do {
            root = try JSONDecoder().decode(JSONValue.self, from: data)
        } catch {
            return .failure(MCPConfigErrors(["不是合法的 JSON"]))
        }
        guard case .object(let object) = root else { return .failure(MCPConfigErrors(["最外层要是一个对象 {…}"])) }
        var problems: [String] = []
        for key in object.keys.sorted() where key != "servers" {
            problems.append("最外层有认不得的字段「\(key)」(只认 servers)")
        }
        var servers: [MCPServerConfig] = []
        switch object["servers"] {
        case nil: break
        case .array(let items):
            var seen = Set<String>()
            for (index, element) in items.enumerated() {
                var at = "servers[\(index)]"
                guard case .object(let item) = element else { problems.append("\(at) 要是对象 {…}"); continue }
                if case .string(let name)? = item["name"], MCPServerConfig.isValidName(name) {
                    at += "(\(name))"
                    if !seen.insert(name).inserted { problems.append("\(at) 名字「\(name)」重复了") }
                }
                let parsed = MCPServerConfig.parse(item, at: at)
                if let server = parsed.server { servers.append(server) }
                problems += parsed.problems
            }
        default:
            problems.append("servers 要是数组 […]")
        }
        if problems.isEmpty { return .success(MCPConfig(servers: servers.sorted { $0.name < $1.name })) }
        return .failure(MCPConfigErrors(problems))
    }
}

/// 一份配置的全部问题
public struct MCPConfigErrors: Error, Equatable, Sendable {
    public let problems: [String]

    public init(_ problems: [String]) {
        self.problems = problems
    }
}

/// 拉起 / 连接时解析配置出的问题
public enum MCPConfigProblem: Error, Equatable, Sendable {
    /// 值里引用的环境变量没有定义(列出变量名)
    case unresolvedVariables([String])
    /// 值写的是 `${keychain}`,钥匙串里却没有这一格(列出环境变量或请求头的名字)
    case missingStoredValues([String])
}

/// 一个 server 的定义。`env` 与 `headers` 的值里可以写 `${变量名}`,取自 Vela 进程的环境变量
/// (从 Finder 启动的 app 拿不到登录 shell 里设的变量,要 `launchctl setenv`);别把密钥写进 `args`,这里不遮它
public struct MCPServerConfig: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible,
    CustomReflectable {
    public enum Transport: Sendable, Equatable {
        case stdio(command: String, args: [String], env: [String: String])
        case http(url: URL, headers: [String: String])
    }

    public let name: String
    public let transport: Transport
    /// 拉起到工具清单到手最多等几秒(第一次用 npx 拉 server 要现下载,给得宽)
    public let startupSeconds: Int

    public static let defaultStartupSeconds = 30
    /// 整个值写成它:真值在钥匙串里,由调用方按这一格去取(ADR-0040)。不能与别的字拼在一起写
    public static let keychainMark = "${keychain}"
    static let startupRange = 5...300

    public init(name: String, transport: Transport, startupSeconds: Int = MCPServerConfig.defaultStartupSeconds) {
        self.name = name
        self.transport = transport
        self.startupSeconds = startupSeconds
    }

    /// server 名的写法:1–32 个小写字母、数字、- 或 _,以字母或数字开头;不许连续下划线、不以 _ 结尾
    /// (工具名 `mcp__<server>__<tool>` 靠两个下划线分段,见 AgentCore 的 `MCPToolName`)
    public static func isValidName(_ name: String) -> Bool {
        guard let first = name.unicodeScalars.first, (1...32).contains(name.unicodeScalars.count),
              ("a"..."z").contains(first) || ("0"..."9").contains(first) else { return false }
        let allowed = { (c: Unicode.Scalar) in ("a"..."z").contains(c) || ("0"..."9").contains(c) || c == "-" || c == "_" }
        return name.unicodeScalars.allSatisfy(allowed) && !name.contains("__") && !name.hasSuffix("_")
    }

    static let allowedKeys: Set<String> = ["name", "command", "args", "env", "url", "headers", "startupSeconds"]

    /// 一项 → server;这一项里的错一次报全(有问题时 server 为 nil)
    static func parse(_ item: [String: JSONValue], at: String) -> (server: MCPServerConfig?, problems: [String]) {
        var problems: [String] = []
        for key in item.keys.sorted() where !allowedKeys.contains(key) {
            problems.append("\(at) 有认不得的字段「\(key)」(只认 \(allowedKeys.sorted().joined(separator: "、")))")
        }
        guard case .string(let name)? = item["name"], isValidName(name) else {
            problems.append("\(at) 的 name 要是 1–32 个小写字母、数字、- 或 _,以字母或数字开头,不含连续下划线、不以 _ 结尾")
            return (nil, problems)
        }
        var startup = defaultStartupSeconds
        switch item["startupSeconds"] {
        case nil: break
        case .number(let seconds)? where seconds == seconds.rounded() && startupRange.contains(Int(seconds)):
            startup = Int(seconds)
        default:
            problems.append("\(at) 的 startupSeconds 要是 \(startupRange.lowerBound)–\(startupRange.upperBound) 之间的整数")
        }

        let hasCommand = item["command"] != nil, hasURL = item["url"] != nil
        if hasCommand == hasURL {
            problems.append("\(at) 要有 command(本地 server 的一条命令)或 url(远程 server 的地址)其中一个")
        }
        var transport: Transport?
        if hasCommand {
            if let built = local(item, at: at, problems: &problems), !hasURL { transport = built }
        }
        if hasURL {
            if let built = remote(item, at: at, problems: &problems), !hasCommand { transport = built }
        }
        guard problems.isEmpty, let transport else { return (nil, problems) }
        return (MCPServerConfig(name: name, transport: transport, startupSeconds: startup), [])
    }

    private static func local(_ item: [String: JSONValue], at: String,
                              problems: inout [String]) -> Transport? {
        guard case .string(let command)? = item["command"], !command.trimmingCharacters(in: .whitespaces).isEmpty else {
            problems.append("\(at) 的 command 要是非空的命令(如 npx、uvx 或程序的完整路径)")
            return nil
        }
        var args: [String] = []
        switch item["args"] {
        case nil: break
        case .array(let values)? where values.allSatisfy({ if case .string = $0 { true } else { false } }):
            args = values.map { $0.stringValue ?? "" }
        default:
            problems.append("\(at) 的 args 要是字符串数组 […]")
        }
        let env = stringMap(item["env"], key: "env", at: at, problems: &problems) ?? [:]
        if item["headers"] != nil { problems.append("\(at) 的 headers 只能和 url 一起用(本地 server 不发 HTTP 请求)") }
        return .stdio(command: command, args: args, env: env)
    }

    private static func remote(_ item: [String: JSONValue], at: String,
                               problems: inout [String]) -> Transport? {
        guard case .string(let text)? = item["url"], let url = URL(string: text), acceptable(url: url) else {
            problems.append("\(at) 的 url 要是 http(s) 地址并带主机名,不带 # 片段、不把账号密码写在地里(放进 headers);"
                + "非 https 的只认本机(localhost、127.0.0.1、::1)")
            return nil
        }
        let headers = stringMap(item["headers"], key: "headers", at: at, problems: &problems) ?? [:]
        for (header, value) in headers.sorted(by: { $0.key < $1.key }) {
            if !isHeaderName(header) { problems.append("\(at) 的 headers 里「\(header)」不是合法的请求头名字") }
            if value.unicodeScalars.contains(where: \.isControlCharacter) {
                problems.append("\(at) 的 headers 里「\(header)」的值带换行或控制字符")
            }
        }
        if item["args"] != nil { problems.append("\(at) 的 args 只能和 command 一起用") }
        if item["env"] != nil { problems.append("\(at) 的 env 只能和 command 一起用") }
        return .http(url: url, headers: headers)
    }

    /// 对象,值都是字符串
    private static func stringMap(_ value: JSONValue?, key: String, at: String,
                                  problems: inout [String]) -> [String: String]? {
        guard let value else { return [:] }
        guard case .object(let map) = value, map.values.allSatisfy({ if case .string = $0 { true } else { false } }) else {
            problems.append("\(at) 的 \(key) 要是对象 {…},值都是字符串")
            return nil
        }
        let values = map.mapValues { $0.stringValue ?? "" }
        for name in values.keys.sorted() where values[name] != keychainMark && values[name]?.contains(keychainMark) == true {
            problems.append("\(at) 的 \(key) 里「\(name)」:\(keychainMark) 代表整个值,不能和别的字写在一起;要换就整个重填(令牌前面的 Bearer 也要写)")
        }
        return values
    }

    /// 远程地址的要求:带主机名;只有本机地址允许明文 http;不收 # 片段与写在地址里的账号密码
    static func acceptable(url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), ["https", "http"].contains(scheme), let host = url.host,
              !host.isEmpty, url.fragment == nil, url.user == nil, url.password == nil else { return false }
        return scheme == "https" || isLoopback(host)
    }

    static func isLoopback(_ host: String) -> Bool {
        let lower = host.lowercased()
        if lower == "localhost" || lower.hasSuffix(".localhost") || lower == "::1" { return true }
        // 只认 127.0.0.0/8 的 IPv4 字面量:按前缀认的话 127.0.0.1.evil.example 也成了本机
        let parts = lower.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 4 && parts.first == "127"
            && parts.allSatisfy { $0.allSatisfy(\.isNumber) && UInt8($0) != nil }
    }

    /// 请求头名字(RFC 9110 的 token):字母、数字与 `!#$%&'*+-.^_`|~`
    static func isHeaderName(_ name: String) -> Bool {
        !name.isEmpty && name.unicodeScalars.allSatisfy { scalar in
            scalar.isASCII && (CharacterSet.alphanumerics.contains(scalar) || "!#$%&'*+-.^_`|~".unicodeScalars.contains(scalar))
        }
    }

    // MARK: - 取值

    /// 本地 server 的环境变量:Vela 进程的环境,并上这一项写的 `env`(值里的 `${变量}` 换成环境变量)。
    /// `PATH` 由调用方先放好再传进来。`named` 是只给点了名的变量:`env` 里写了 `${变量}` 才拿得到,不进继承的那一份
    public func environment(inheriting base: [String: String], named: [String: String] = [:],
                            stored: (String) throws -> String? = { _ in nil }) throws -> [String: String] {
        guard case .stdio(_, _, let env) = transport else { return base }
        return try Self.expanding(env, in: base.merging(named) { _, new in new }, stored: stored, merging: base)
    }

    /// 远程 server 的请求头(值里的 `${变量}` 换成环境变量);本地 server 给空
    public func resolvedHeaders(in environment: [String: String],
                                stored: (String) throws -> String? = { _ in nil }) throws -> [String: String] {
        guard case .http(_, let headers) = transport else { return [:] }
        return try Self.expanding(headers, in: environment, stored: stored, merging: [:])
    }

    private static func expanding(_ values: [String: String], in environment: [String: String],
                                  stored: (String) throws -> String?, merging base: [String: String]) throws -> [String: String] {
        var result = base
        var unresolved = Set<String>()
        var missing = Set<String>()
        for (key, value) in values {
            guard value != keychainMark else {
                if let found = try stored(key) { result[key] = found } else { missing.insert(key) }
                continue
            }
            result[key] = expand(value, in: environment, unresolved: &unresolved)
        }
        if !missing.isEmpty { throw MCPConfigProblem.missingStoredValues(missing.sorted()) }
        if !unresolved.isEmpty { throw MCPConfigProblem.unresolvedVariables(unresolved.sorted()) }
        return result
    }

    /// `${变量}` 换成环境变量(变量名:字母、数字、下划线,不以数字开头);没有定义的记下来,原文先留着。
    /// 不是这个写法的 `${`(后面不是变量名加右括号)不算引用,原文留着
    static func expand(_ value: String, in environment: [String: String], unresolved: inout Set<String>) -> String {
        var result = ""
        var index = value.startIndex
        while index < value.endIndex {
            let next = value.index(after: index)
            guard value[index] == "$", next < value.endIndex, value[next] == "{" else {
                result.append(value[index])
                index = next
                continue
            }
            var cursor = value.index(after: next)
            let nameStart = cursor
            while cursor < value.endIndex, value[cursor].isASCII,
                  value[cursor] == "_" || value[cursor].isLetter || value[cursor].isNumber {
                cursor = value.index(after: cursor)
            }
            guard cursor > nameStart, !value[nameStart].isNumber, cursor < value.endIndex, value[cursor] == "}" else {
                result.append(value[index])
                index = next
                continue
            }
            let variable = String(value[nameStart..<cursor])
            if let found = environment[variable] {
                result += found
            } else {
                unresolved.insert(variable)
                result += "${\(variable)}"
            }
            index = value.index(after: cursor)
        }
        return result
    }

    // MARK: - 打印时遮蔽

    /// 打印(日志、测试失败信息、调试器)时 `env`、`headers` 只露名字,值一律遮住
    public var description: String {
        let detail: String
        switch transport {
        case .stdio(let command, let args, let env):
            detail = "stdio: \(command) \(args.joined(separator: " "))"
                + (env.isEmpty ? "" : ", env: [\(env.keys.sorted().joined(separator: "、"))],值已遮住")
        case .http(let url, let headers):
            detail = "http: \(url)" + (headers.isEmpty ? "" : ", headers: [\(headers.keys.sorted().joined(separator: "、"))],值已遮住")
        }
        return "MCPServerConfig(\(name), \(detail), startup: \(startupSeconds)s)"
    }

    public var debugDescription: String { description }

    public var customMirror: Mirror {
        var shown: [(String, Any)] = []
        switch transport {
        case .stdio(let command, let args, let env):
            shown = [("command", command), ("args", args), ("env", env.keys.sorted())]
        case .http(let url, let headers):
            shown = [("url", url), ("headers", headers.keys.sorted())]
        }
        let children: [(String, Any)] = [("name", name), ("transport", shown), ("startupSeconds", startupSeconds)]
        return Mirror(self, children: children, displayStyle: .struct)
    }
}

private extension Unicode.Scalar {
    /// C0 控制字符与 DEL:请求头的名字与值里出现就能折行伪造请求头
    var isControlCharacter: Bool {
        value < 0x20 || value == 0x7f
    }
}
