import Foundation
import Testing
@testable import Plugins

/// 内存里的插件目录:键是相对路径,值是文件内容
struct FakeFolder {
    var files: [String: String]

    func read(_ path: String) -> Data? {
        files[path].map { Data($0.utf8) }
    }

    func list(_ path: String) -> [String]? {
        let prefix = path.isEmpty ? "" : path + "/"
        let names = Set(files.keys.filter { $0.hasPrefix(prefix) }.compactMap {
            $0.dropFirst(prefix.count).split(separator: "/").first.map(String.init)
        })
        return names.isEmpty ? nil : names.sorted()
    }

    func parse(_ folderName: String = "demo") -> Result<PluginManifest, PluginManifestError> {
        PluginManifest.parse(folderName: folderName, read: read, list: list)
    }
}

let manifestPath = ".claude-plugin/plugin.json"

func manifest(_ json: String, extra: [String: String] = [:]) -> Result<PluginManifest, PluginManifestError> {
    FakeFolder(files: extra.merging([manifestPath: json]) { first, _ in first }).parse()
}

func parsed(_ result: Result<PluginManifest, PluginManifestError>, sourceLocation: SourceLocation = #_sourceLocation) throws -> PluginManifest {
    switch result {
    case let .success(value): return value
    case let .failure(error):
        Issue.record("没解析出来:\(error.message)", sourceLocation: sourceLocation)
        throw error
    }
}

func message(_ result: Result<PluginManifest, PluginManifestError>) -> String? {
    if case let .failure(error) = result { return error.message }
    return nil
}
