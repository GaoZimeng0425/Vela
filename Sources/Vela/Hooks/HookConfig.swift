import AgentCore
import Darwin
import Foundation

/// 一条钩子规则(ADR-0028 第 12 节):循环走到 `event` 这个点时,调 `server` 上的 `tool`。
/// 写法照 Claude Code 的 `mcp_tool` 钩子:一条处理器原样搬得过来,外层的事件名换成循环的事件名
struct HookRule: Sendable, Equatable {
    let event: String
    let server: String
    let tool: String
    /// 传给工具的参数;字符串值里的 `${路径}` 从事件载荷里取(`HookInput`)。没写就是不传参数
    let input: JSONValue?
    /// 一次调用最多等多久
    let timeout: Duration
    /// 失败(超时、连不上、报错、翻译不出)时拦不拦:默认不拦,当没意见
    let blockOnFailure: Bool

    /// 挂钩名:出错原因与会话记录里写它
    var hookName: String { "MCP:\(server)/\(tool)" }
}

/// `~/.vela/hooks.json` 里现在生效的全部规则
struct HookConfig: Sendable, Equatable {
    /// 按事件归并之前的样子:同一个事件上几条规则按这个先后挂,先挂的先收到
    var rules: [HookRule]

    static let empty = HookConfig(rules: [])

    var isEmpty: Bool { rules.isEmpty }
    var servers: Set<String> { Set(rules.map(\.server)) }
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
                        if seen.insert("\(event) \(rule.server)/\(rule.tool)").inserted {
                            rules.append(rule)
                        } else {
                            problems.append("\(at) 与同一事件上的另一条重复了(\(rule.server)/\(rule.tool))")
                        }
                    }
                }
            }
        default:
            problems.append("hooks 要是对象 {事件名: [规则…]}")
        }
        return problems.isEmpty ? .success(HookConfig(rules: rules)) : .failure(HookConfigErrors(problems))
    }
}

extension HookRule {
    private static let known = ["type", "server", "tool", "input", "timeout", "onFailure"]
    /// 时限的上限:会话层给每次 MCP 调用的时限就是 60 秒(MCPClient.Options.callTimeout),再长会被它先收走
    static let maxTimeout: Duration = .seconds(60)

    static func parse(_ value: JSONValue, event: String, at: String) -> Result<HookRule, HookConfigErrors> {
        guard case .object(let given) = value else { return .failure(HookConfigErrors(["\(at) 要是对象 {…}"])) }
        var problems: [String] = []
        for key in given.keys.sorted() where !known.contains(key) {
            problems.append("\(at) 有认不得的字段「\(key)」(只认 \(known.joined(separator: "、")))")
        }
        // type 照 Claude Code 的写法可写可不写;写了只认 mcp_tool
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
        var timeout = HookWire.defaultTimeout
        if let listed = given["timeout"] {
            if let value = seconds(listed) {
                timeout = .milliseconds((value * 1000).rounded())
            } else {
                problems.append("\(at) 的 timeout 要是正数(秒),最大 \(Int(maxTimeout.components.seconds))")
            }
        }
        var blockOnFailure = false
        if let listed = given["onFailure"] {
            switch listed {
            case .string("continue"): break
            case .string("block"): blockOnFailure = true
            default: problems.append("\(at) 的 onFailure 只认 \"continue\" 或 \"block\"")
            }
        }
        guard problems.isEmpty, let server, let tool else { return .failure(HookConfigErrors(problems)) }
        return .success(HookRule(event: event, server: server, tool: tool, input: input, timeout: timeout,
                                 blockOnFailure: blockOnFailure))
    }

    private static func name(_ value: JSONValue?) -> String? {
        guard case .string(let text)? = value, !text.isEmpty else { return nil }
        return text
    }

    /// 时限的秒数:正数、有限、不超过上限才认
    private static func seconds(_ value: JSONValue) -> Double? {
        guard case .number(let number) = value, number.isFinite, number > 0,
              number <= Double(maxTimeout.components.seconds) else { return nil }
        return number
    }
}

/// 一份 hooks.json 的全部问题
struct HookConfigErrors: Error, Equatable, Sendable {
    let problems: [String]

    init(_ problems: [String]) { self.problems = problems }
}
