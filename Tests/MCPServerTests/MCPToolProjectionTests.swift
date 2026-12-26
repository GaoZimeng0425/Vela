import AgentCore
import Foundation
import MCP
import Testing
@testable import MCPServer

/// MCP 工具的投影(ADR-0018 第 3、4 条):schema → 工具目录;模型的调用 → server 的参数;回包 → 工具结果。
@Suite("MCPToolProjection", .timeLimit(.minutes(1)))
struct MCPToolProjectionTests {
    private func tool(_ name: String = "create_issue", description: String? = "开一个 issue",
                      schema: String) throws -> MCP.Tool {
        MCP.Tool(name: name, description: description, inputSchema: try JSONDecoder().decode(Value.self, from: Data(schema.utf8)))
    }

    private func value(_ json: String) throws -> Value {
        try JSONDecoder().decode(Value.self, from: Data(json.utf8))
    }

    @Test("标量平铺:字符串、数字、布尔(写成 string)、嵌套收成 JSON 文本;enum 并进说明;必填按 required")
    func projectsSchema() throws {
        let projection = MCPToolProjection.make(server: "gh", tool: try tool(schema: #"""
        {"type": "object",
         "properties": {
           "title": {"type": "string", "description": "标题"},
           "count": {"type": "integer", "description": "数量"},
           "ratio": {"type": "number"},
           "dry_run": {"type": "boolean", "description": "只演练"},
           "labels": {"type": "array", "items": {"type": "string"}, "description": "标签"},
           "assignee": {"anyOf": [{"type": "string"}, {"type": "null"}], "description": "经办人"},
           "state": {"enum": ["open", "closed"], "description": "状态"},
           "meta": {"properties": {"a": {"type": "string"}}}
         },
         "required": ["title", "count"]}
        """#))
        #expect(projection.name == "mcp__gh__create_issue")
        #expect(projection.toolName == "create_issue")
        #expect(projection.spec.name == "mcp__gh__create_issue")
        #expect(projection.spec.description == "开一个 issue")
        let params = Dictionary(uniqueKeysWithValues: projection.spec.parameters.map { ($0.name, $0) })
        #expect(params["title"] == ToolParam(type: "string", name: "title", description: "标题", required: true))
        #expect(params["count"] == ToolParam(type: "number", name: "count", description: "数量", required: true))
        #expect(params["ratio"] == ToolParam(type: "number", name: "ratio", description: "", required: false))
        #expect(params["dry_run"] == ToolParam(type: "string", name: "dry_run", description: "只演练;写 true 或 false", required: false))
        #expect(params["assignee"]?.description == "经办人;可以留空")
        #expect(params["assignee"]?.type == "string")
        #expect(params["state"]?.description == "状态;可选值:open、closed")
        #expect(params["labels"]?.type == "string")
        #expect(params["labels"]?.description.hasPrefix("标签;JSON 文本,照这个结构:") == true)
        #expect(params["labels"]?.description.contains(#""items""#) == true)
        #expect(params["meta"]?.type == "string") // 没有 type 但有 properties:对象,收成 JSON 文本
        #expect(projection.required == ["title", "count"])
        // 没有参数
        #expect(MCPToolProjection.make(server: "s", tool: try tool("ping", description: nil, schema: #"{"type": "object"}"#))
            .spec == ToolSpec(name: "mcp__s__ping", description: "", parameters: []))
    }

    @Test("说明的上限按字节:叠满组合符的一个字进不来,正常的中文不变短")
    func descriptionBytes() throws {
        let stacked = "a" + String(repeating: "\u{301}", count: 400_000)
        let projection = MCPToolProjection.make(server: "s", tool: try tool(description: "看 " + stacked, schema: #"{"type": "object"}"#))
        #expect(projection.spec.description == "看 ")
    }

    @Test("说明太长的截短;JSON 提示太长的截短并带省略号")
    func truncates() throws {
        let long = String(repeating: "字", count: 2_000)
        let projection = MCPToolProjection.make(server: "s", tool: try tool(description: long, schema: #"{"type": "object"}"#))
        #expect(projection.spec.description.utf8.count == MCPToolProjection.maxDescription)
        let properties = (1...40).map { "\"k\($0)\": {\"type\": \"string\", \"description\": \"\($0)\"}" }.joined(separator: ",")
        let big = MCPToolProjection.make(server: "s", tool: try tool(schema: #"{"type": "object", "properties": {"p": {"type": "object", "properties": {\#(properties)}}}}"#))
        let hint = big.spec.parameters[0].description
        #expect(hint.hasSuffix("…") && hint.count < MCPToolProjection.maxSchemaHint + 40)
    }

    @Test("模型给的值按 schema 转回:数字字符串变数字、整数值发整数、\"true\" 变布尔、JSON 文本解析成对象")
    func coercesArguments() throws {
        let projection = MCPToolProjection.make(server: "s", tool: try tool(schema: #"""
        {"type": "object", "properties": {
          "title": {"type": "string"}, "count": {"type": "integer"}, "ratio": {"type": "number"},
          "dry": {"type": "boolean"}, "labels": {"type": "array"}, "extra": {"type": "string"}
        }, "required": ["title"]}
        """#))
        let arguments: JSONValue = .object([
            "title": .string("修登录"), "count": .string("3"), "ratio": .number(0.5), "dry": .string("TRUE"),
            "labels": .string("[\"bug\",\"ui\"]"), "other": .number(7),
        ])
        let converted = try projection.arguments(for: ToolCall(id: "", name: projection.name, arguments: arguments)).get()
        #expect(converted == [
            "title": .string("修登录"), "count": .int(3), "ratio": .double(0.5), "dry": .bool(true),
            "labels": .array([.string("bug"), .string("ui")]), "other": .int(7),
        ])
        // 直接给对象也行;整数值的 number 参数发整数
        let object: JSONValue = .object(["title": .string("x"), "labels": .object(["a": .bool(false)]), "ratio": .string("2")])
        #expect(try projection.arguments(for: ToolCall(id: "", name: projection.name, arguments: object)).get()
            == ["title": .string("x"), "labels": .object(["a": .bool(false)]), "ratio": .int(2)])
    }

    @Test("缺必填的、类型转不过来的:报出是哪个参数,整次调用不发")
    func rejectsBadArguments() throws {
        let projection = MCPToolProjection.make(server: "s", tool: try tool(schema: #"""
        {"type": "object", "properties": {
          "title": {"type": "string"}, "count": {"type": "integer"}, "dry": {"type": "boolean"},
          "labels": {"type": "object"}, "who": {"anyOf": [{"type": "string"}, {"type": "null"}]}
        }, "required": ["title"]}
        """#))
        func error(_ arguments: JSONValue) -> MCPToolError? {
            if case .failure(let error) = projection.arguments(for: ToolCall(id: "", name: projection.name, arguments: arguments)) { error } else { nil }
        }
        #expect(error(.object([:])) == .invalidArguments("缺少必填的参数 title"))
        #expect(error(.object(["title": .string("x"), "count": .number(2.5)])) == .invalidArguments("参数 count 要是整数"))
        #expect(error(.object(["title": .string("x"), "count": .string("abc")])) == .invalidArguments("参数 count 要是数字"))
        #expect(error(.object(["title": .string("x"), "count": .number(1e300)])) == .invalidArguments("参数 count 的数字超出范围"))
        #expect(error(.object(["title": .string("x"), "dry": .string("yes")])) == .invalidArguments("参数 dry 写 true 或 false"))
        #expect(error(.object(["title": .string("x"), "labels": .string("不是 JSON")])) == .invalidArguments("参数 labels 要是合法的 JSON 文本"))
        #expect(error(.object(["title": .string("x"), "labels": .number(1)])) == .invalidArguments("参数 labels 要是 JSON 文本(对象或数组)"))
        // 多个问题一起报,按参数名的顺序
        let both = error(.object(["dry": .number(1), "count": .number(0.5)]))
        #expect(both == .invalidArguments("参数 count 要是整数;参数 dry 写 true 或 false;缺少必填的参数 title"))
        #expect(error(.string("x")) == .invalidArguments("参数要是一个对象"))
    }

    @Test("空值:允许空的发了 null,不许空的当成没给(必填的报缺参)")
    func nulls() throws {
        let projection = MCPToolProjection.make(server: "s", tool: try tool(schema: #"""
        {"type": "object", "properties": {"title": {"type": "string"}, "who": {"anyOf": [{"type": "string"}, {"type": "null"}]},
            "note": {"type": "string"}}, "required": ["title"]}
        """#))
        #expect(try projection.arguments(for: ToolCall(id: "", name: projection.name,
                                                       arguments: .object(["title": .string("x"), "who": .null, "note": .null]))).get()
                == ["title": .string("x"), "who": .null])
        #expect(projection.arguments(for: ToolCall(id: "", name: projection.name, arguments: .object(["title": .null])))
            == .failure(.invalidArguments("缺少必填的参数 title")))
    }

    @Test("回包:文字接起来;isError 按失败;图片与二进制写明看不到;只有 structuredContent 的给 JSON;太长的截掉")
    func mapsResults() throws {
        let text = Tool.Content.text(text: "第一段", annotations: nil, _meta: nil)
        let image = Tool.Content.image(data: "AAAA", mimeType: "image/png", annotations: nil, _meta: nil)
        let resource = Tool.Content.resource(resource: .text("文件内容", uri: "file:///a.txt", mimeType: "text/plain"), annotations: nil, _meta: nil)
        let link = Tool.Content.resourceLink(uri: "https://x.example/1", name: "issue", title: "Issue 1", description: "说明",
                                             mimeType: nil, annotations: nil)
        #expect(MCPToolProjection.result(content: [text, resource, image, link], isError: nil, structuredContent: nil)
            == .success("第一段\n[file:///a.txt]\n文件内容\n[图片(image/png),这里看不到]\n[Issue 1](https://x.example/1) 说明"))
        let failed = MCPToolProjection.result(content: [text], isError: true, structuredContent: nil)
        #expect(!failed.ok && failed.detail == "第一段")
        #expect(MCPToolProjection.result(content: [], isError: nil, structuredContent: try value(#"{"ok": true, "n": 2}"#))
            == .success(#"{"n":2,"ok":true}"#))
        #expect(MCPToolProjection.result(content: [], isError: nil, structuredContent: nil) == .success("(没有返回内容)"))

        let long = String(repeating: "a", count: MCPToolProjection.maxResult + 500)
        let truncated = MCPToolProjection.result(content: [.text(text: long, annotations: nil, _meta: nil)], isError: nil,
                                                 structuredContent: nil)
        #expect(truncated.detail.hasSuffix("\n…(共 \(MCPToolProjection.maxResult + 500) 字,只留前 \(MCPToolProjection.maxResult) 字)"))
        #expect(truncated.detail.count < MCPToolProjection.maxResult + 100)
    }
}
