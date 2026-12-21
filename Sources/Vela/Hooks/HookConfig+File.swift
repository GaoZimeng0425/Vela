import AgentCore
import Foundation

extension HookConfig {
    /// 写成 hooks.json 的文本(设置页保存用,ADR-0038):写法与手写的同一套,读回来是同一份规则。
    /// 规则按事件归并,同一个事件上的先后照 `rules` 里的;没写参数、时限是默认值、失败不拦的都不写
    static func fileData(_ config: HookConfig) throws -> Data {
        var byEvent: [String: [FileRule]] = [:]
        for rule in config.rules { byEvent[rule.event, default: []].append(FileRule(rule)) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(File(hooks: byEvent))
    }

    /// 这份规则写成文件、读回来有没有问题;空 = 能保存。只查文件这一层(事件名、重名),表单里边填边查用的就是它
    static func fileProblems(_ config: HookConfig) -> [String] {
        guard let data = try? fileData(config) else { return ["配置写不成文件"] }
        return problems(in: data)
    }

    /// 一段 hooks.json 文本的问题(读的那一套的话)
    static func problems(in data: Data) -> [String] {
        if case .failure(let errors) = parse(data) { return errors.problems }
        return []
    }
}

/// 文件的形状:没写的字段是 nil,不进 JSON
private struct File: Encodable {
    let hooks: [String: [FileRule]]
}

private struct FileRule: Encodable {
    let server: String?
    let tool: String?
    let input: JSONValue?
    /// 跑命令的规则才有;有它就不是 MCP 的规则
    let command: String?
    /// 秒
    let timeout: Double?
    /// 只有「拦下」才写
    let onFailure: String?

    init(_ rule: HookRule) {
        // 默认时限不写
        timeout = rule.timeout == HookWire.defaultTimeout ? nil : rule.timeoutSeconds
        onFailure = rule.blockOnFailure ? "block" : nil
        switch rule.action {
        case .mcpTool(let server, let tool, let input):
            self.server = server
            self.tool = tool
            self.input = input
            command = nil
        case .command(let command):
            server = nil
            tool = nil
            input = nil
            self.command = command
        }
    }
}
