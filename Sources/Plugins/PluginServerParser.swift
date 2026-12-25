import Foundation

/// MCP 服务的定义:根目录的 .mcp.json,再盖上清单的 mcpServers。别人定的格式,认不得的字段忽略
enum PluginServerParser {
    struct Outcome {
        let usable: [PluginServer]
        /// 用不了的那几个为什么
        let problems: [PluginManifestError]
        let hasBundle: Bool
    }

    private struct Sources {
        var entries: [String: Any] = [:]
        var readFiles = Set<String>()
        var hasBundle = false
    }

    static func servers(_ declared: Any?, files: PluginFiles) throws(PluginManifestError) -> Outcome {
        var sources = Sources()
        if files.read(".mcp.json") != nil { try merge(file: ".mcp.json", files: files, into: &sources) }
        let items = declared.map { $0 as? [Any] ?? [$0] } ?? []
        for item in items {
            if let inline = item as? [String: Any] {
                sources.entries.merge(inline) { _, later in later }
            } else if let path = item as? String {
                if path.hasSuffix(".mcpb") || path.hasPrefix("https://") {
                    sources.hasBundle = true
                } else {
                    try merge(file: PluginComponentPath.relative(path), files: files, into: &sources)
                }
            } else {
                throw .malformed(place: "mcpServers", reason: "要是对象、./ 开头的路径,或它们的数组")
            }
        }
        var usable: [PluginServer] = []
        var problems: [PluginManifestError] = []
        for name in sources.entries.keys.sorted() {
            do {
                try usable.append(server(name, sources.entries[name]))
            } catch {
                switch error {
                case .unsupportedTransport, .headersHelper: problems.append(error)
                default: throw error
                }
            }
        }
        return Outcome(usable: usable, problems: problems, hasBundle: sources.hasBundle)
    }

    private static func merge(file: String, files: PluginFiles, into sources: inout Sources) throws(PluginManifestError) {
        guard sources.readFiles.insert(file).inserted else { return }
        guard let data = files.read(file) else { throw .malformed(place: "mcpServers", reason: "找不到 \(file)") }
        let object = try PluginJSON.object(data, file: file)
        // 有没有 mcpServers 这一层都认
        let entries = object["mcpServers"] as? [String: Any] ?? object
        sources.entries.merge(entries) { _, later in later }
    }

    private static func server(_ name: String, _ value: Any?) throws(PluginManifestError) -> PluginServer {
        let place = "服务「\(name)」"
        guard let entry = value as? [String: Any] else { throw .malformed(place: place, reason: "要是一个对象") }
        if entry["headersHelper"] != nil { throw .headersHelper(server: name) }
        let kind = entry["type"] as? String ?? (entry["url"] == nil ? "stdio" : "http")
        let oauth = entry["oauth"] as? [String: Any]
        switch kind {
        case "stdio":
            guard let command = entry["command"] as? String, !command.isEmpty else { throw .malformed(place: place, reason: "缺 command") }
            return try PluginServer(name: name, transport: .stdio(
                command: command,
                arguments: PluginJSON.strings(entry["args"], place: place + "的 args"),
                environment: PluginJSON.stringMap(entry["env"], place: place + "的 env")
            ))
        case "http", "streamable-http":
            guard let url = entry["url"] as? String, !url.isEmpty else { throw .malformed(place: place, reason: "缺 url") }
            return try PluginServer(
                name: name, transport: .http(url: url, headers: PluginJSON.stringMap(entry["headers"], place: place + "的 headers")),
                presetClientID: oauth?["clientId"] as? String
            )
        default:
            throw .unsupportedTransport(server: name, kind: kind == "sse" ? "SSE" : kind)
        }
    }
}
