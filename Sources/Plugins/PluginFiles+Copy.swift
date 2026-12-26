import Foundation

/// 把仓库里的一个插件目录拷进它自己的 `code/`
enum PluginCode {
    /// 只拷普通文件与目录,不带 `.git`。写权限不去掉:插件写不进靠沙箱
    static func copy(_ source: URL, to destination: URL) throws {
        let manager = FileManager.default
        try manager.createDirectory(at: destination, withIntermediateDirectories: true)
        for name in try manager.contentsOfDirectory(atPath: source.path) where name.lowercased() != ".git" {
            let from = source.appendingPathComponent(name)
            let to = destination.appendingPathComponent(name)
            switch (try? manager.attributesOfItem(atPath: from.path))?[.type] as? FileAttributeType {
            case .typeDirectory: try copy(from, to: to)
            case .typeRegular: try manager.copyItem(at: from, to: to)
            default: continue
            }
        }
    }
}
