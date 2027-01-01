import Foundation
import SessionCore

/// 与外部 agent 收发时出的错
public struct ACPError: LocalizedError, Equatable {
    /// 协议里的错误码;不是对方回的错(进程退了、超时、回的东西看不懂)为 nil
    public let code: Int?
    public let message: String

    public init(_ message: String, code: Int? = nil) {
        self.code = code
        self.message = message
    }

    /// 协议规定:要先登录
    public var needsLogin: Bool { code == -32000 }
    public var errorDescription: String? { message }

    init(reply: JSONValue) {
        let details = reply["data"]?["details"]?.stringValue.map { ":\($0)" } ?? ""
        self.init((reply["message"]?.stringValue ?? "没说原因") + details, code: reply["code"]?.doubleValue.map { Int($0) })
    }
}

/// 它能做什么(`initialize` 的回答)
public struct ACPCapabilities: Sendable, Equatable {
    public let resumes: Bool
    public let loads: Bool
    /// 一轮跑到一半能插话(`_session/steering` 扩展)
    public let steers: Bool

    init(_ reply: JSONValue) {
        let agent = reply["agentCapabilities"]
        resumes = agent?["sessionCapabilities"]?["resume"].map { $0 != .null } ?? false
        loads = agent?["loadSession"] == .bool(true)
        steers = reply["_meta"]?["steering"]?["supported"] == .bool(true)
    }
}

/// 一次工具调用,或它的一次更新:没提到的字段是 nil
public struct ACPToolCall: Sendable, Equatable {
    public enum Status: String, Sendable { case pending, inProgress = "in_progress", completed, failed }

    public let id: String
    public let title: String?
    /// read、edit、delete、move、search、execute、think、fetch、switch_mode、other
    public let kind: String?
    public let status: Status?
    /// 动到的文件
    public let paths: [String]
    public let input: JSONValue?
    /// 给人看的输出:文字原样,改文件写改了哪个
    public let output: String?

    public init?(_ value: JSONValue) {
        guard let id = value["toolCallId"]?.stringValue else { return nil }
        self.id = id
        title = value["title"]?.stringValue
        kind = value["kind"]?.stringValue
        status = value["status"]?.stringValue.flatMap(Status.init)
        paths = value["locations"]?.items.compactMap { $0["path"]?.stringValue } ?? []
        input = value["rawInput"].flatMap { $0 == .null ? nil : $0 }
        let shown = value["content"]?.items.compactMap(Self.text) ?? []
        output = shown.isEmpty ? nil : shown.joined(separator: "\n")
    }

    private init(id: String, title: String?, kind: String?, status: Status?, paths: [String], input: JSONValue?, output: String?) {
        self.id = id
        self.title = title
        self.kind = kind
        self.status = status
        self.paths = paths
        self.input = input
        self.output = output
    }

    /// 接上一次更新:提到的换掉,没提到的照旧
    public func updated(by next: ACPToolCall) -> ACPToolCall {
        ACPToolCall(id: id, title: next.title ?? title, kind: next.kind ?? kind, status: next.status ?? status,
                    paths: next.paths.isEmpty ? paths : next.paths, input: next.input ?? input, output: next.output ?? output)
    }

    /// 要跑的命令:跑命令那一类、输入里写了才有
    public var command: String? {
        guard kind == "execute" else { return nil }
        return input?["command"]?.stringValue ?? input?["cmd"]?.stringValue
    }

    private static func text(_ part: JSONValue) -> String? {
        switch part["type"]?.stringValue {
        case "content": part["content"]?["text"]?.stringValue
        case "diff": part["path"]?.stringValue.map { "改了 \($0)" }
        default: nil
        }
    }
}

/// 一轮里它发来的进展
public enum ACPUpdate: Sendable, Equatable {
    case message(String)
    case tool(ACPToolCall)
    /// 用不上的(思考、计划、用量、可用命令……)
    case other

    init(_ value: JSONValue) {
        switch value["sessionUpdate"]?.stringValue {
        case "agent_message_chunk": self = value["content"]?["text"]?.stringValue.map(Self.message) ?? .other
        case "tool_call", "tool_call_update": self = ACPToolCall(value).map(Self.tool) ?? .other
        default: self = .other
        }
    }
}

/// 它来问能不能做
public struct ACPPermissionRequest: Sendable, Equatable {
    public enum Choice: String, Sendable {
        case allowOnce = "allow_once", allowAlways = "allow_always", rejectOnce = "reject_once", rejectAlways = "reject_always"
    }

    public let tool: ACPToolCall
    private let options: [Choice: String]

    init?(_ params: JSONValue) {
        guard let tool = params["toolCall"].flatMap(ACPToolCall.init) else { return nil }
        self.tool = tool
        options = (params["options"]?.items ?? []).reduce(into: [:]) { found, option in
            guard let id = option["optionId"]?.stringValue, let kind = option["kind"]?.stringValue.flatMap(Choice.init),
                  found[kind] == nil else { return }
            found[kind] = id
        }
    }

    public func offers(_ choice: Choice) -> Bool { options[choice] != nil }

    /// 按这一项回答;它没给这一项就是「取消」(协议里唯一的另一种回答,不会变成放行)
    func reply(_ choice: Choice?) -> JSONValue {
        guard let id = choice.flatMap({ options[$0] }) else { return .object(["outcome": .object(["outcome": .string("cancelled")])]) }
        return .object(["outcome": .object(["outcome": .string("selected"), "optionId": .string(id)])])
    }
}

/// 一轮怎么结束的
public enum ACPStopReason: Sendable, Equatable {
    case endTurn, maxTokens, maxTurnRequests, refusal, cancelled
    case unknown(String)

    init(_ text: String) {
        switch text {
        case "end_turn": self = .endTurn
        case "max_tokens": self = .maxTokens
        case "max_turn_requests": self = .maxTurnRequests
        case "refusal": self = .refusal
        case "cancelled": self = .cancelled
        default: self = .unknown(text)
        }
    }
}

extension JSONValue {
    /// 数组的各项;不是数组为空
    var items: [JSONValue] { if case .array(let values) = self { values } else { [] } }
}
