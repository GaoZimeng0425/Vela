import Foundation

/// 把仓库里的一个插件目录拷进它自己的 `code/`,以及收拾这种只读目录
enum PluginCode {
    /// 只拷普通文件与目录,不带 `.git`;拷完去掉写权限(保留可执行位)
    static func copy(_ source: URL, to destination: URL) throws {
        let manager = FileManager.default
        try manager.createDirectory(at: destination, withIntermediateDirectories: true)
        for name in try manager.contentsOfDirectory(atPath: source.path) where name.lowercased() != ".git" {
            let from = source.appendingPathComponent(name)
            let to = destination.appendingPathComponent(name)
            switch type(of: from) {
            case .typeDirectory:
                try copy(from, to: to)
            case .typeRegular:
                try manager.copyItem(at: from, to: to)
                let executable = manager.isExecutableFile(atPath: from.path)
                try manager.setAttributes([.posixPermissions: executable ? 0o500 : 0o400], ofItemAtPath: to.path)
            default:
                continue
            }
        }
        try manager.setAttributes([.posixPermissions: 0o500], ofItemAtPath: destination.path)
    }

    /// 只读的目录挪不走、删不掉里面的东西:先把目录的写权限放回来
    static func unlock(_ url: URL) {
        guard type(of: url) == .typeDirectory else { return }
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        for name in (try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? [] {
            unlock(url.appendingPathComponent(name))
        }
    }

    static func remove(_ url: URL) {
        unlock(url)
        try? FileManager.default.removeItem(at: url)
    }

    private static func type(of url: URL) -> FileAttributeType? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.type] as? FileAttributeType
    }
}
