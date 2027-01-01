import Foundation

/// agent 同插件打交道的工具(ADR-0045):发事件、查能发哪些、查插件通没通。插件收发走 EventHub,不是每个动作一个工具
public enum EventTools {
    public static let send = "send_event"
    public static let list = "list_events"
    public static let status = "plugin_status"
    public static let all: Set<String> = [send, list, status]
}

/// 要发给插件的一件事,写作「<插件>.<动作>」。门控、发送、显示读同一份写法;写得不对的一概认不出
public struct PluginEvent: Equatable, Sendable {
    public let plugin: String
    public let action: String

    /// 插件名是小写字母、数字、-(最长 32),动作名是字母、数字、_、-(最长 64),中间正好一个点
    public init?(_ text: String) {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 2,
              Self.fits(parts[0], limit: 32, { $0.isLowercase || $0.isNumber || $0 == "-" }),
              Self.fits(parts[1], limit: 64, { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" })
        else { return nil }
        plugin = parts[0]
        action = parts[1]
    }

    /// 调用里 `event` 参数写的那一件
    public init?(call: ToolCall) {
        guard case .string(let text)? = call.arguments["event"] else { return nil }
        self.init(text)
    }

    public var name: String { "\(plugin).\(action)" }

    public enum ArgumentsProblem: Error, Equatable, Sendable {
        case notJSON, notObject

        public var reason: String {
            switch self {
            case .notJSON: "arguments 不是 JSON 文本"
            case .notObject: "arguments 不是对象"
            }
        }
    }

    /// 调用里 `arguments` 参数给的对象;写成 JSON 文本的也认,没给是空对象
    public static func arguments(of call: ToolCall) -> Result<JSONValue, ArgumentsProblem> {
        switch call.arguments["arguments"] {
        case nil, .null: return .success(.object([:]))
        case .object(let object): return .success(.object(object))
        case .string(let text):
            guard let parsed = try? JSONDecoder().decode(JSONValue.self, from: Data(text.utf8)) else { return .failure(.notJSON) }
            guard case .object = parsed else { return .failure(.notObject) }
            return .success(parsed)
        default: return .failure(.notObject)
        }
    }

    private static func fits(_ text: String, limit: Int, _ allowed: (Character) -> Bool) -> Bool {
        (1...limit).contains(text.utf8.count) && text.allSatisfy { $0.isASCII && allowed($0) }
    }
}
