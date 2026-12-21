import AgentCore
import Darwin
import Foundation

/// 一条规则做的事(ADR-0028 第 12、15 节):循环走到事件上时,调远端的工具或在用户的 shell 里跑一条命令
enum HookAction: Sendable, Equatable {
    /// 调 `mcp.json` 里 server 上的 tool;`input` 里的 `${路径}` 按事件载荷代入(`HookInput`)
    case mcpTool(server: String, tool: String, input: JSONValue?)
    /// 跑这条命令:事件载荷的 JSON 写在它的标准输入上,标准输出按同一个事件上 MCP 钩子的形状认
    case command(String)
}

/// 一条钩子规则(ADR-0028 第 12、15 节):循环走到 `event` 这个点时做 `action` 里的事。
/// MCP 的写法照 Claude Code 的 `mcp_tool` 钩子,命令的照它的 `command` 钩子:一条处理器原样搬得过来,外层的事件名换成循环的事件名
struct HookRule: Sendable, Equatable {
    let event: String
    let action: HookAction
    /// 一次调用最多等多久
    let timeout: Duration
    /// 失败(超时、没跑成、翻译不出)时拦不拦:默认不拦,当没意见
    let blockOnFailure: Bool

    /// 挂钩名:出错原因与会话记录里写它
    var hookName: String {
        switch action {
        case .mcpTool(let server, let tool, _): "MCP:\(server)/\(tool)"
        case .command(let command): "命令:\(command)"
        }
    }

    /// MCP 的规则才有;跑命令的不占 server 清单
    var server: String? {
        if case .mcpTool(let server, _, _) = action { return server }
        return nil
    }

    var tool: String? {
        if case .mcpTool(_, let tool, _) = action { return tool }
        return nil
    }

    /// 传给工具的参数;没写就是不传参数
    var input: JSONValue? {
        if case .mcpTool(_, _, let input) = action { return input }
        return nil
    }

    /// 跑命令的规则才有
    var command: String? {
        if case .command(let command) = action { return command }
        return nil
    }
}

/// `~/.vela/hooks.json` 里现在生效的全部规则
struct HookConfig: Sendable, Equatable {
    /// 按事件归并之前的样子:同一个事件上几条规则按这个先后挂,先挂的先收到
    var rules: [HookRule]

    static let empty = HookConfig(rules: [])

    var isEmpty: Bool { rules.isEmpty }
    /// 规则涉及的 server:跑命令的不连 server,不在里面
    var servers: Set<String> { Set(rules.compactMap(\.server)) }
}

extension HookConfig {
    /// 解析 hooks.json。认不得的字段、事件名、写法的值都算错;一个文件里的错一次报全
    static func parse(_ data: Data) -> Result<HookConfig, HookConfigErrors> {
        let root: JSONValue
        do {
            root = try JSONDecoder().decode(JSONValue.self, from: data)
        } catch {
            return .failure(HookConfigErrors(["不是合法的 JSON"]))
        }
        guard case .object(let object) = root else { return .failure(HookConfigErrors(["最外层要是一个对象 {…}"])) }
        var problems: [String] = []
        for key in object.keys.sorted() where key != "hooks" {
            problems.append("最外层有认不得的字段「\(key)」(只认 hooks)")
        }
        var rules: [HookRule] = []
        var seen = Set<String>()
        switch object["hooks"] {
        case nil:
            break
        case .object(let events):
            for event in events.keys.sorted() {
                guard HookWire.eventNames.contains(event) else {
                    problems.append("hooks 里有认不得的事件「\(event)」(能挂:\(HookWire.eventNames.joined(separator: "、")))")
                    continue
                }
                guard case .array(let listed) = events[event] else {
                    problems.append("hooks.\(event) 要是数组 […]")
                    continue
                }
                for (index, element) in listed.enumerated() {
                    let at = "hooks.\(event)[\(index)]"
                    switch HookRule.parse(element, event: event, at: at) {
                    case .failure(let found): problems += found.problems
                    case .success(let rule):
                        if seen.insert(rule.identity).inserted {
                            rules.append(rule)
                        } else {
                            problems.append("\(at) 与同一事件上的另一条重复了(\(duplication(rule)))")
                        }
                    }
                }
            }
        default:
            problems.append("hooks 要是对象 {事件名: [规则…]}")
        }
        return problems.isEmpty ? .success(HookConfig(rules: rules)) : .failure(HookConfigErrors(problems))
    }

    /// 重复报错里带的标识:同一个事件上它俩一样才算重复
    private static func duplication(_ rule: HookRule) -> String {
        switch rule.action {
        case .mcpTool(let server, let tool, _): "\(server)/\(tool)"
        case .command(let command): command
        }
    }
}

extension HookRule {
    /// 时限的上限:钩子站在循环的每个点上,每一步都要等它(会话层给每次 MCP 调用的时限也是 60 秒)
    static let maxTimeout: Duration = .seconds(60)

    static func parse(_ value: JSONValue, event: String, at: String) -> Result<HookRule, HookConfigErrors> {
        guard case .object(let given) = value else { return .failure(HookConfigErrors(["\(at) 要是对象 {…}"])) }
        // 带着一条命令的就是跑命令的规则;type 写了 command 的也按它认
        if given["command"] != nil || given["type"] == .string("command") {
            return parseCommand(given, event: event, at: at)
        }
        return parseMCPTool(given, event: event, at: at)
    }

    /// MCP 的规则:type 照 Claude Code 的写法可写可不写,写了只认 mcp_tool
    private static func parseMCPTool(_ given: [String: JSONValue], event: String, at: String) -> Result<HookRule, HookConfigErrors> {
        let known = ["type", "server", "tool", "input", "timeout", "onFailure"]
        var problems: [String] = []
        for key in given.keys.sorted() where !known.contains(key) {
            problems.append("\(at) 有认不得的字段「\(key)」(只认 \(known.joined(separator: "、")))")
        }
        if let type = given["type"], type != .string("mcp_tool") {
            problems.append("\(at) 的 type 只认 \"mcp_tool\"")
        }
        let server = name(given["server"])
        let tool = name(given["tool"])
        if server == nil { problems.append("\(at) 缺 server(写 mcp.json 里那个 server 的名字),或它不是非空的字符串") }
        if tool == nil { problems.append("\(at) 缺 tool,或它不是非空的字符串") }
        var input: JSONValue?
        if let listed = given["input"] {
            if case .object = listed {
                input = listed
            } else {
                problems.append("\(at) 的 input 要是对象 {…}")
            }
        }
        let timeout = Self.timeout(given["timeout"], at: at, into: &problems)
        let blockOnFailure = Self.onFailure(given["onFailure"], at: at, into: &problems)
        guard problems.isEmpty, let server, let tool else { return .failure(HookConfigErrors(problems)) }
        return .success(HookRule(event: event, action: .mcpTool(server: server, tool: tool, input: input),
                                 timeout: timeout, blockOnFailure: blockOnFailure))
    }

    /// 跑命令的规则:type 可写可不写,写了只认 command;载荷整份进标准输入,没有参数可写
    private static func parseCommand(_ given: [String: JSONValue], event: String, at: String) -> Result<HookRule, HookConfigErrors> {
        let known = ["type", "command", "timeout", "onFailure"]
        var problems: [String] = []
        for key in given.keys.sorted() where !known.contains(key) {
            problems.append("\(at) 有认不得的字段「\(key)」(只认 \(known.joined(separator: "、")))")
        }
        if let type = given["type"], type != .string("command") {
            problems.append("\(at) 的 type 只认 \"command\"")
        }
        // 全是空白的命令跑不出东西,按缺了算
        let command = given["command"].flatMap(Self.command)
        if command == nil { problems.append("\(at) 缺 command(要跑的那条命令),或它不是非空的字符串") }
        let timeout = Self.timeout(given["timeout"], at: at, into: &problems)
        let blockOnFailure = Self.onFailure(given["onFailure"], at: at, into: &problems)
        guard problems.isEmpty, let command else { return .failure(HookConfigErrors(problems)) }
        return .success(HookRule(event: event, action: .command(command), timeout: timeout, blockOnFailure: blockOnFailure))
    }

    private static func name(_ value: JSONValue?) -> String? {
        guard case .string(let text)? = value, !text.isEmpty else { return nil }
        return text
    }

    private static func command(_ value: JSONValue) -> String? {
        guard case .string(let text) = value, !text.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        return text
    }

    /// 时限的秒数:正数、有限、不超过上限才认
    private static func seconds(_ value: JSONValue) -> Double? {
        guard case .number(let number) = value, number.isFinite, number > 0,
              number <= Double(maxTimeout.components.seconds) else { return nil }
        return number
    }

    /// 时限:没写用默认;写错的记下问题,也用默认(错误已经让整份不采用,这里的值落不成规则)
    private static func timeout(_ listed: JSONValue?, at: String, into problems: inout [String]) -> Duration {
        guard let listed else { return HookWire.defaultTimeout }
        guard let value = seconds(listed) else {
            problems.append("\(at) 的 timeout 要是正数(秒),最大 \(Int(maxTimeout.components.seconds))")
            return HookWire.defaultTimeout
        }
        return .milliseconds((value * 1000).rounded())
    }

    /// 失败拦不拦:写 block 才拦
    private static func onFailure(_ listed: JSONValue?, at: String, into problems: inout [String]) -> Bool {
        guard let listed else { return false }
        switch listed {
        case .string("continue"): return false
        case .string("block"): return true
        default:
            problems.append("\(at) 的 onFailure 只认 \"continue\" 或 \"block\"")
            return false
        }
    }
}

/// 一份 hooks.json 的全部问题
struct HookConfigErrors: Error, Equatable, Sendable {
    let problems: [String]

    init(_ problems: [String]) { self.problems = problems }
}
