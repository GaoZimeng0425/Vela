import Foundation

// MARK: - 工具抽象:一个工具 = 声明(schema) + async 执行

public struct ToolResult: Sendable {
    public let output: String
    public let isError: Bool

    public init(output: String, isError: Bool = false) {
        self.output = output
        self.isError = isError
    }
}

public protocol AgentTool: Sendable {
    var schema: ToolSchema { get }
    func execute(argumentsJSON: String) async throws -> ToolResult
}

public struct ToolRegistry: Sendable {
    private let tools: [any AgentTool]

    public init(_ tools: [any AgentTool]) {
        self.tools = tools
    }

    public var schemas: [ToolSchema] { tools.map(\.schema) }

    public func tool(named name: String) -> (any AgentTool)? {
        tools.first { $0.schema.name == name }
    }
}
