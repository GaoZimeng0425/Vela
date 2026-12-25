import Foundation

/// 读插件目录的两个口:`read` 给文件内容,`list` 给目录里的名字;都用相对路径,没有就是 nil
struct PluginFiles {
    let read: (String) -> Data?
    let list: (String) -> [String]?

    func exists(_ path: String) -> Bool {
        read(path) != nil || list(path) != nil
    }
}

extension PluginManifest {
    /// 纯函数:文件由调用方递进来(设计 b.4)
    public static func parse(
        folderName: String,
        read: (String) -> Data?,
        list: (String) -> [String]?
    ) -> Result<PluginManifest, PluginManifestError> {
        withoutActuallyEscaping(read) { read in
            withoutActuallyEscaping(list) { list in
                Result { () throws(PluginManifestError) in
                    try parse(folderName: folderName, files: PluginFiles(read: read, list: list))
                }
            }
        }
    }

    private static func parse(folderName: String, files: PluginFiles) throws(PluginManifestError) -> PluginManifest {
        let root = try manifestObject(files)
        let name = try root["name"].map { value throws(PluginManifestError) in
            guard let text = value as? String else { throw .malformed(place: "name", reason: "要是文字") }
            return text
        } ?? folderName
        guard PluginName.isValid(name) else { throw .invalidName(name) }

        let services = try PluginServiceParser.services(root["services"])
        let servers = try PluginServerParser.servers(root["mcpServers"], files: files)
        let skills = try PluginSkillParser.skills(root["skills"], files: files)
        let channels = try PluginParameterParser.channels(root["channels"])
        let declared = try PluginParameterParser.parameters(root["userConfig"]) + channels
        let parameters = try PluginParameterParser.withUndeclared(declared, services: services, servers: servers.usable)
        let unsupported = unsupportedParts(root, files: files, bundles: servers.hasBundle)

        if services.isEmpty, servers.usable.isEmpty, skills.isEmpty {
            if let problem = servers.problems.first { throw problem }
            throw .nothingUsable(unsupported)
        }
        let presets = servers.usable.filter { $0.presetClientID != nil }.map {
            "服务「\($0.name)」要用插件作者预先登记的应用登录,Vela 还不支持,登录不了。"
        }
        return PluginManifest(
            name: name, title: root["displayName"] as? String ?? name, version: root["version"] as? String,
            summary: root["description"] as? String ?? "", parameters: parameters, services: services,
            servers: servers.usable, skills: skills, unsupported: unsupported,
            notices: servers.problems.map(\.message) + presets
        )
    }

    /// .vela-plugin 优先、不合并;两个都没有但有 .mcp.json 也认
    private static func manifestObject(_ files: PluginFiles) throws(PluginManifestError) -> [String: Any] {
        for path in [".vela-plugin/plugin.json", ".claude-plugin/plugin.json"] {
            if let data = files.read(path) { return try PluginJSON.object(data, file: "plugin.json") }
        }
        if files.read(".mcp.json") != nil { return [:] }
        let folders = collectionFolders(files)
        throw folders.isEmpty ? .noPlugin : .collection(folders)
    }

    /// 一批插件:合集清单里指到本仓库的,或下一两层里像插件的目录
    private static func collectionFolders(_ files: PluginFiles) -> [String] {
        var found = Set<String>()
        if let data = files.read(".claude-plugin/marketplace.json"),
           let entries = (try? PluginJSON.object(data, file: "marketplace.json"))?["plugins"] as? [[String: Any]] {
            for case let source as String in entries.map({ $0["source"] }) where source.hasPrefix("./") {
                found.insert(String(source.dropFirst(2)))
            }
        }
        if found.isEmpty {
            let parents = ["", "plugins/", "external_plugins/"]
            for parent in parents {
                for child in files.list(String(parent.dropLast())) ?? [] {
                    let path = parent + child
                    let marks = [".claude-plugin/plugin.json", ".vela-plugin/plugin.json", ".mcp.json"]
                    if marks.contains(where: { files.read(path + "/" + $0) != nil }) { found.insert(path) }
                }
            }
        }
        return found.sorted()
    }

    private static func unsupportedParts(_ root: [String: Any], files: PluginFiles, bundles: Bool) -> [String] {
        let defaults = [
            "agents": "agents", "commands": "commands", "hooks": "hooks/hooks.json", "lspServers": ".lsp.json",
            "monitors": "monitors/monitors.json", "outputStyles": "output-styles", "themes": "themes", "workflows": "workflows",
        ]
        let experimental = root["experimental"] as? [String: Any] ?? [:]
        var parts = defaults.filter { key, path in
            root[key] != nil || experimental[key] != nil || files.exists(path)
        }.map(\.key)
        if (root["channels"] as? [Any])?.isEmpty == false { parts.append("channels") }
        if bundles { parts.append(".mcpb") }
        return parts.sorted()
    }
}
