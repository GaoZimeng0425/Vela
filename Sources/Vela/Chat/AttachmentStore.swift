import Foundation
import Session

/// 没有稳定原文件的附件(粘贴的图、浏览器里拖来的图、文件承诺、系统临时目录里的文件)存在这里:
/// 一件一个 `attachments/<uuid>/` 目录,目录 0700、文件 0600。只建、只删自己根目录下的东西,不跟随符号链接。
struct AttachmentStore: Sendable {
    let root: URL
    /// 系统临时目录:里面的文件随时会被收走(截图缩略图拖出来的就在这儿),添加时要存一份
    let temporaryRoots: [URL]

    static let standard = AttachmentStore(root: VelaHome.url("attachments"), temporaryRoots: [
        FileManager.default.temporaryDirectory,
        URL(fileURLWithPath: "/tmp"),
        URL(fileURLWithPath: "/var/tmp"),
        URL(fileURLWithPath: "/var/folders"),
    ])

    enum Failure: Error { case notADirectory, notRegular, outside }

    /// 在不在系统临时目录里(按解开符号链接后的真实路径比);自己目录里的不算
    func isTemporary(_ url: URL) -> Bool {
        !Self.isInside(url, root) && temporaryRoots.contains { Self.isInside(url, $0) }
    }

    /// 按解开符号链接后的真实路径比
    static func isInside(_ url: URL, _ directory: URL) -> Bool {
        let base = directory.resolvingSymlinksInPath().path
        return url.resolvingSymlinksInPath().path.hasPrefix(base.hasSuffix("/") ? base : base + "/")
    }

    /// 建一个新的、空的附件目录
    func makeDirectory() throws -> URL {
        let manager = FileManager.default
        try manager.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard Self.type(of: root) == .typeDirectory else { throw Failure.notADirectory } // 根被换成链接:不往里写
        try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
        // 不进 Time Machine 备份:30 天的保留期管不到备份里的副本
        var excluded = root
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        _ = try? excluded.setResourceValues(values) // 设不上不拦这次添加
        let directory = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return directory
    }

    func save(_ data: Data, name: String) throws -> URL {
        let file = try makeDirectory().appendingPathComponent(name, isDirectory: false)
        guard FileManager.default.createFile(atPath: file.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        return file
    }

    /// 把临时目录里的一个文件存一份过来(链接先解开,存的是它指向的内容)。没存成的不留半份
    func copy(_ source: URL) throws -> URL {
        let real = source.resolvingSymlinksInPath()
        guard Self.type(of: real) == .typeRegular else { throw Failure.notRegular }
        let directory = try makeDirectory()
        let file = directory.appendingPathComponent(source.lastPathComponent, isDirectory: false)
        do {
            try FileManager.default.copyItem(at: real, to: file)
            try secure(file)
            return file
        } catch {
            Self.remove(directory)
            throw error
        }
    }

    /// 别人写进我们目录的东西(文件承诺):只认普通文件与文件夹,并收紧权限
    func secure(_ url: URL) throws {
        guard Self.isInside(url, root) else { throw Failure.outside } // 别处的文件(含指向别处的链接)不改它的权限
        let permissions: Int
        switch Self.type(of: url) {
        case .typeRegular: permissions = 0o600
        case .typeDirectory: permissions = 0o700
        default: throw Failure.notRegular
        }
        Self.unlock(url) // 原文件上了锁的,锁跟着副本过来:不解开既改不了权限,以后也删不掉
        try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: url.path)
    }

    /// 删掉一个不要了的、自己目录里的文件,连同空下来的那层目录;别处的不动
    func discard(_ url: URL) {
        let parent = url.deletingLastPathComponent()
        guard Self.isInside(parent, root) else { return }
        let manager = FileManager.default
        Self.remove(url) // 删不掉的到保留期再清
        if (try? manager.contentsOfDirectory(atPath: parent.path))?.isEmpty == true { try? manager.removeItem(at: parent) }
    }

    /// 删掉超过保留期的附件目录。只删根目录下以 UUID 命名的真目录,链接与别的东西一概不动
    func prune(keepingDays days: Int = AgentSessions.retentionDays, now: Date = Date()) {
        let manager = FileManager.default
        guard Self.type(of: root) == .typeDirectory,
              let names = try? manager.contentsOfDirectory(atPath: root.path) else { return }
        let floor = now.addingTimeInterval(-Double(days) * 86_400)
        for name in names where UUID(uuidString: name) != nil {
            let directory = root.appendingPathComponent(name, isDirectory: true)
            let attributes = try? manager.attributesOfItem(atPath: directory.path) // 不跟随链接
            guard attributes?[.type] as? FileAttributeType == .typeDirectory,
                  let modified = attributes?[.modificationDate] as? Date, modified < floor else { continue }
            Self.remove(directory) // 删不掉的下一天再试
        }
    }

    /// 删自己目录里的一项:里面上了锁的先解开
    private static func remove(_ url: URL) {
        unlock(url)
        if let walker = FileManager.default.enumerator(at: url, includingPropertiesForKeys: nil) { // 不跟随链接
            for case let item as URL in walker { unlock(item) }
        }
        try? FileManager.default.removeItem(at: url)
    }

    private static func unlock(_ url: URL) {
        guard type(of: url) != .typeSymbolicLink else { return }
        try? FileManager.default.setAttributes([.immutable: false, .appendOnly: false], ofItemAtPath: url.path)
    }

    /// 这一项本身是什么(链接就是链接,不往下跟)
    private static func type(of url: URL) -> FileAttributeType? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.type] as? FileAttributeType
    }
}
