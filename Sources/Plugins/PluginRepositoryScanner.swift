import Foundation

/// 仓库目录里扫到的一个插件
struct ScannedPlugin {
    /// 相对扫的那个目录;根是空字符串
    let path: String
    let name: String
    let manifest: PluginManifest?
    let problem: String?
}

struct ScannedRepository {
    var plugins: [ScannedPlugin] = []
    /// 合集清单里指到别处的:名字 → 原因
    var skipped: [String: String] = [:]
}

/// 一个仓库里有哪些插件:根目录有清单的就是它一个;有 marketplace.json 的按它;都没有的看下一两层
enum PluginRepositoryScanner {
    /// `rootName`:根目录就是插件、清单又没写名字时用的名字
    static func scan(_ directory: URL, rootName: String) -> ScannedRepository {
        let root = PluginDirectory(root: directory)
        let files = PluginFiles(read: root.read, list: root.list)
        let marketplace = files.read(".claude-plugin/marketplace.json")
        let isPlugin = PluginManifest.manifestPaths.contains(where: files.exists)
            || (marketplace == nil && files.exists(".mcp.json"))
        if isPlugin { return ScannedRepository(plugins: [plugin("", in: directory, fallback: rootName)]) }
        var result = ScannedRepository(skipped: marketplace.map(elsewhere) ?? [:])
        result.plugins = PluginManifest.collectionFolders(files).map { folder in
            let path = folder.split(separator: "/").filter { $0 != "." }.joined(separator: "/")
            let name = path.split(separator: "/").last.map(String.init) ?? rootName
            guard isInside(path), root.list(path) != nil else {
                return ScannedPlugin(path: path, name: name, manifest: nil, problem: "仓库里没有这个目录,或指到仓库外面了")
            }
            return plugin(path, in: directory, fallback: name)
        }
        return result
    }

    private static func isInside(_ path: String) -> Bool {
        !path.split(separator: "/").contains { $0 == ".." || $0.lowercased() == ".git" }
    }

    private static func plugin(_ path: String, in directory: URL, fallback: String) -> ScannedPlugin {
        let folder = path.isEmpty ? directory : directory.appendingPathComponent(path, isDirectory: true)
        let reader = PluginDirectory(root: folder)
        switch reader.manifest(folderName: fallback) {
        case let .success(manifest):
            return ScannedPlugin(path: path, name: manifest.name, manifest: manifest, problem: nil)
        case let .failure(error):
            return ScannedPlugin(path: path, name: writtenName(reader) ?? fallback, manifest: nil, problem: error.message)
        }
    }

    /// 清单别处写坏了,名字多半还读得出
    private static func writtenName(_ reader: PluginDirectory) -> String? {
        PluginManifest.manifestPaths.lazy.compactMap { path in
            reader.read(path).flatMap { (try? PluginJSON.object($0, file: path))?["name"] as? String }
        }.first
    }

    private static func elsewhere(_ marketplace: Data) -> [String: String] {
        let object = try? PluginJSON.object(marketplace, file: "marketplace.json")
        let entries = object?["plugins"] as? [[String: Any]] ?? []
        let outside = entries.filter { ($0["source"] as? String)?.hasPrefix("./") != true }
        return Dictionary(outside.compactMap { entry in
            (entry["name"] as? String).map { (PluginText.line($0), "合集清单把它指到了别的仓库,没有登记") }
        }) { first, _ in first }
    }
}
