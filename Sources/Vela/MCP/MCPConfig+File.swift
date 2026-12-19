import Foundation
import MCPServer

extension MCPConfig {
    /// 写成 mcp.json 的文本(设置页保存用,ADR-0038):字段与手写的写法同一套,读回来是同一份配置。
    /// 键按字母排,server 按名字排。`args`、`env`、`headers` 是空的、`startupSeconds` 是默认值的都不写,与解析时「可省」同一个口径
    static func fileData(_ config: MCPConfig) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(File(servers: config.servers.sorted { $0.name < $1.name }.map(FileServer.init)))
    }

    /// 这份配置写成文件、读回来有没有问题;空 = 能保存。只查文件这一层(写法、名字、地址),表单里边填边查用的就是它。
    /// 问题原文照读的那一套(「servers[0](files) 的 command 要是…」)
    static func fileProblems(_ config: MCPConfig) -> [String] {
        guard let data = try? fileData(config) else { return ["配置写不成文件"] }
        return problems(in: data)
    }

    /// 一段 mcp.json 文本的问题(读的那一套的话)
    static func problems(in data: Data) -> [String] {
        if case .failure(let errors) = parse(data) { return errors.problems }
        return []
    }
}

/// 文件的形状:没写的字段是 nil,不进 JSON
private struct File: Encodable {
    let servers: [FileServer]
}

private struct FileServer: Encodable {
    let name: String
    let startupSeconds: Int?
    /// 本地 server(Vela 拉起的子进程)
    let command: String?
    let args: [String]?
    let env: [String: String]?
    /// 远程 server(HTTP 地址)
    let url: URL?
    let headers: [String: String]?

    init(_ server: MCPServerConfig) {
        name = server.name
        startupSeconds = server.startupSeconds == MCPServerConfig.defaultStartupSeconds ? nil : server.startupSeconds
        switch server.transport {
        case .stdio(let command, let args, let env):
            self.command = command
            self.args = args.isEmpty ? nil : args
            self.env = env.isEmpty ? nil : env
            url = nil
            headers = nil
        case .http(let url, let headers):
            command = nil
            args = nil
            env = nil
            self.url = url
            self.headers = headers.isEmpty ? nil : headers
        }
    }
}
