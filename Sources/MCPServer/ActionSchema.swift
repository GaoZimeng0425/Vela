import AgentCore
import Foundation
import MCP

/// 一份 JSON Schema(插件清单里动作的 `inputSchema`,ADR-0045)变成工具目录里的样子、把模型给的参数转回去:
/// 与 MCP 工具同一套投影(`MCPToolProjection`)
public struct ActionSchema: Sendable {
    private let projection: MCPToolProjection

    /// `schema` 是 JSON 原文;读不出按没有参数
    public init(name: String, description: String, schema: Data) {
        let value = (try? JSONDecoder().decode(MCP.Value.self, from: schema)) ?? .object([:])
        projection = MCPToolProjection.make(server: "", tool: Tool(name: name, description: description, inputSchema: value),
                                            name: name)
    }

    public var spec: ToolSpec { projection.spec }

    /// 模型给的参数 → 按 schema 对好类型的 JSON 原文(键排过序:同样的参数出同样的字节)
    public func arguments(for call: ToolCall) -> Result<Data, MCPToolError> {
        projection.arguments(for: call).flatMap { values in
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            guard let data = try? encoder.encode(MCP.Value.object(values)) else {
                return .failure(.invalidArguments("参数写不成 JSON"))
            }
            return .success(data)
        }
    }
}
