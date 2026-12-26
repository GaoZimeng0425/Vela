import AgentCore
import Foundation
import MCP

/// server 的一个工具投影成工具目录里的样子(ADR-0018 第 3、4 条),并把模型的调用转回 server 要的参数。
///
/// 参数的投影:inputSchema 的标量平铺成 ToolParam——字符串照旧;整数、数字 → number;布尔 → string(写 true / false);
/// 嵌套的对象、数组收成一个 string 参数(JSON 文本);enum 并进 description。模型给的值按同一个 schema 转回去:
/// "true" / "false" 变回布尔,数字字符串变回数字,JSON 文本解析成对象或数组
struct MCPToolProjection: Equatable, Sendable {
    /// 属于哪个 server(配置里的名字)
    let server: String
    /// 注册表里的名字(`mcp__<server>__<tool>`)
    let name: String
    /// server 那边的原名
    let toolName: String
    let spec: ToolSpec
    /// 各参数的原始 schema(转回参数时按它对类型)
    let schemas: [String: MCP.Value]
    /// 必填的参数
    let required: Set<String>

    /// 工具说明的上限(UTF-8 字节,约 1024 个汉字):再长也看不完,会话记录与每一步请求都带着它
    static let maxDescription = 3_072
    /// JSON 文本参数后面附的 schema 提示的上限
    static let maxSchemaHint = 300
    /// 回喂的工具结果的上限(字符):再长的截掉并写明
    static let maxResult = 20_000

    /// 一个工具 → 投影。一个 server 的全部工具要经 `all(server:tools:)`:那里才分得开清洗后撞名的工具
    static func make(server: String, tool: MCP.Tool) -> MCPToolProjection {
        make(server: server, tool: tool, name: MCPToolName.make(server: server, tool: tool.name))
    }

    /// 一个 server 的全部工具 → 投影,名字互不相同(「a.b」与「a_b」清洗后一样:后到的尾部补原名的短哈希)。
    /// 拼不出独一份名字的工具不要
    static func all(server: String, tools: [MCP.Tool]) -> [MCPToolProjection] {
        let names = MCPToolName.make(server: server, tools: tools.map(\.name))
        return zip(tools, names).compactMap { tool, name in name.map { make(server: server, tool: tool, name: $0) } }
    }

    static func make(server: String, tool: MCP.Tool, name: String) -> MCPToolProjection {
        let properties = tool.inputSchema["properties"]?.objectValue ?? [:]
        let required = Set((tool.inputSchema["required"]?.arrayValue ?? []).compactMap(\.stringValue))
        let parameters = properties.sorted { $0.key < $1.key }.map { key, schema in
            let kind = Kind.of(schema)
            return ToolParam(type: kind.paramType, name: key,
                             description: describe(schema, kind: kind), required: required.contains(key))
        }
        let description = (tool.description ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return MCPToolProjection(
            server: server, name: name, toolName: tool.name,
            spec: ToolSpec(name: name, description: ByteLimit.prefix(description, bytes: maxDescription), parameters: parameters),
            schemas: properties, required: required)
    }

    /// 模型给的参数 → server 要的参数。schema 里没有的参数原样带上,由 server 自己校验
    func arguments(for call: ToolCall) -> Result<[String: MCP.Value], MCPToolError> {
        guard case .object(let object) = call.arguments else {
            return .failure(.invalidArguments("参数要是一个对象"))
        }
        var result: [String: MCP.Value] = [:]
        var problems: [String] = []
        for (key, schema) in schemas.sorted(by: { $0.key < $1.key }) {
            let kind = Kind.of(schema)
            let nullable = Kind.isNullable(schema)
            guard let value = object[key], value != .null else {
                // 没给:必填又不许空的报缺参;写了 null 而这边不许空的,当成没给(server 多半不收 null)
                let explicitlyEmpty = object[key] != nil
                if required.contains(key), !(explicitlyEmpty && nullable) { problems.append("缺少必填的参数 \(key)") }
                else if explicitlyEmpty, nullable { result[key] = .null }
                continue
            }
            switch Self.coerce(value, kind: kind, name: key) {
            case .success(let converted): result[key] = converted
            case .failure(.invalidArguments(let reason)): problems.append(reason)
            }
        }
        for (key, value) in object where schemas[key] == nil { result[key] = Self.mcp(value) }
        return problems.isEmpty ? .success(result) : .failure(.invalidArguments(problems.joined(separator: ";")))
    }

    // MARK: - 参数的类型

    /// 投影后的五种参数类型
    enum Kind: Equatable, Sendable {
        case string, integer, number, boolean, json

        /// ToolParam 里的 type
        var paramType: String {
            switch self {
            case .string, .boolean, .json: "string"
            case .integer, .number: "number"
            }
        }

        /// 从 schema 读出参数是哪一种:`type` 是一个或几个(anyOf / oneOf 也看),没有 type 的看有没有 properties / items
        static func of(_ schema: MCP.Value) -> Kind {
            var names = schema["type"]?.arrayValue?.compactMap(\.stringValue) ?? []
            if let single = schema["type"]?.stringValue { names = [single] }
            if names.isEmpty {
                for union in ["anyOf", "oneOf"] {
                    if let options = schema[union]?.arrayValue { names = options.flatMap { of_names($0) } }
                }
            }
            if names.isEmpty {
                if schema["properties"] != nil { return .json }
                if schema["items"] != nil { return .json }
                return .string
            }
            return switch names.first(where: { $0 != "null" }) {
            case "integer": .integer
            case "number": .number
            case "boolean": .boolean
            case "object", "array": .json
            default: .string
            }
        }

        private static func of_names(_ schema: MCP.Value) -> [String] {
            if let single = schema["type"]?.stringValue { return [single] }
            return schema["type"]?.arrayValue?.compactMap(\.stringValue) ?? []
        }

        /// schema 允不允许空值(类型里有 null,或 union 里有一支是 null)
        static func isNullable(_ schema: MCP.Value) -> Bool {
            let names = of_names(schema) + (schema["anyOf"]?.arrayValue ?? []).flatMap(of_names)
                + (schema["oneOf"]?.arrayValue ?? []).flatMap(of_names)
            return names.contains("null")
        }
    }

    private static func describe(_ schema: MCP.Value, kind: Kind) -> String {
        var parts: [String] = []
        if let text = schema["description"]?.stringValue, !text.isEmpty { parts.append(text) }
        if let cases = schema["enum"]?.arrayValue, !cases.isEmpty {
            parts.append("可选值:" + cases.map { $0.stringValue ?? ($0 == .null ? "null" : Self.compact($0)) }.joined(separator: "、"))
        }
        switch kind {
        case .boolean: parts.append("写 true 或 false")
        case .json:
            var hint = compact(schema)
            if hint.count > maxSchemaHint { hint = String(hint.prefix(maxSchemaHint)) + "…" }
            parts.append("JSON 文本,照这个结构:\(hint)")
        case .string, .integer, .number: break
        }
        if Kind.isNullable(schema) { parts.append("可以留空") }
        return parts.joined(separator: ";")
    }

    /// 按参数的类型把模型给的值转回 server 要的
    private static func coerce(_ value: JSONValue, kind: Kind, name: String) -> Result<MCP.Value, MCPToolError> {
        func invalid(_ reason: String) -> MCPToolError { .invalidArguments(reason) }
        switch kind {
        case .string:
            if let text = value.stringValue { return .success(.string(text)) }
            return .success(.string(value.encoded())) // 给了对象或数组:当 JSON 文本
        case .integer, .number:
            guard let number = value.doubleValue else { return .failure(invalid("参数 \(name) 要是数字")) }
            guard number.isFinite, abs(number) < 9e15 else { return .failure(invalid("参数 \(name) 的数字超出范围")) }
            // 整数值发整数:不少 server 只认整数
            if number == number.rounded() { return .success(.int(Int(number))) }
            guard kind == .number else { return .failure(invalid("参数 \(name) 要是整数")) }
            return .success(.double(number))
        case .boolean:
            if case .bool(let flag) = value { return .success(.bool(flag)) }
            if let text = value.stringValue?.trimmingCharacters(in: .whitespaces).lowercased(), ["true", "false"].contains(text) {
                return .success(.bool(text == "true"))
            }
            return .failure(invalid("参数 \(name) 写 true 或 false"))
        case .json:
            switch value {
            case .object, .array: return .success(mcp(value))
            case .string(let text):
                guard let parsed = try? JSONDecoder().decode(MCP.Value.self, from: Data(text.utf8)) else {
                    return .failure(invalid("参数 \(name) 要是合法的 JSON 文本"))
                }
                return .success(parsed)
            case .null, .bool, .number:
                return .failure(invalid("参数 \(name) 要是 JSON 文本(对象或数组)"))
            }
        }
    }

    // MARK: - 两种值的互转

    static func mcp(_ value: JSONValue) -> MCP.Value {
        switch value {
        case .null: .null
        case .bool(let flag): .bool(flag)
        case .number(let number): number == number.rounded() && abs(number) < 9e15 ? .int(Int(number)) : .double(number)
        case .string(let text): .string(text)
        case .array(let items): .array(items.map(mcp))
        case .object(let object): .object(object.mapValues(mcp))
        }
    }

    static func json(_ value: MCP.Value) -> JSONValue {
        switch value {
        case .null: .null
        case .bool(let flag): .bool(flag)
        case .int(let integer): .number(Double(integer))
        case .double(let number): .number(number)
        case .string(let text): .string(text)
        case .data(_, let data): .string(data.base64EncodedString())
        case .array(let items): .array(items.map(json))
        case .object(let object): .object(object.mapValues(json))
        }
    }

    static func compact(_ value: MCP.Value) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(value) else { return "null" }
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: - 回包

    /// server 的回包 → 工具结果:文字按顺序接起来;嵌入的资源带文字的给文字,图片、音频、二进制这里看不到,写明。
    /// `isError` 为真按失败;只有 structuredContent 没有文字的给 JSON 文本。太长的截掉并写明
    static func result(content: [MCP.Tool.Content], isError: Bool?, structuredContent: MCP.Value?) -> ToolResult {
        var lines: [String] = []
        for item in content {
            switch item {
            case .text(let text, _, _): lines.append(text)
            case .resource(let resource, _, _):
                if let text = resource.text { lines.append("[\(resource.uri)]\n\(text)") } else {
                    lines.append("[资源 \(resource.uri)(\(resource.mimeType ?? "二进制")),这里看不到]")
                }
            case .image(_, let mimeType, _, _): lines.append("[图片(\(mimeType)),这里看不到]")
            case .audio(_, let mimeType, _, _): lines.append("[音频(\(mimeType)),这里听不到]")
            case .resourceLink(let uri, let name, let title, let description, let mimeType, _):
                var line = "[\(title ?? name)](\(uri))"
                if let description, !description.isEmpty { line += " \(description)" }
                if let mimeType { line += "(\(mimeType))" }
                lines.append(line)
            }
        }
        var detail = lines.joined(separator: "\n")
        if detail.isEmpty, let structuredContent {
            var text = compact(structuredContent)
            if text.count > maxResult { text = String(text.prefix(maxResult)) + "…" }
            detail = text
        }
        if detail.isEmpty { detail = "(没有返回内容)" }
        if detail.count > maxResult {
            detail = String(detail.prefix(maxResult)) + "\n…(共 \(detail.count) 字,只留前 \(maxResult) 字)"
        }
        return isError == true ? .failure(detail) : .success(detail)
    }
}

/// 调用 server 的工具时参数不合要求的说明(以失败结果回喂模型,模型照它改)
public enum MCPToolError: Error, Equatable, Sendable {
    case invalidArguments(String)
}

extension MCP.Value {
    subscript(key: String) -> MCP.Value? {
        objectValue?[key]
    }
}
