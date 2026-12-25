import Foundation

/// 扫到的一个插件。读不出或对不上的也在,`problem` 写明原因
public struct InstalledPlugin: Sendable, Equatable {
    /// 目录名就是插件名
    public let name: String
    public let record: PluginRecord?
    public let manifest: PluginManifest?
    /// ${CLAUDE_PLUGIN_ROOT}
    public let codeDirectory: URL
    /// ${CLAUDE_PLUGIN_DATA}
    public let dataDirectory: URL
    public let problem: String?
}

public enum PluginStoreError: Error, Equatable {
    case alreadyInstalled(name: String, source: String)
    case invalidName(String)
    case notInstalled(String)
    case unreadable(name: String, reason: String)
    case unwritable(name: String, reason: String)

    public var message: String {
        PluginText.line(rawMessage)
    }

    private var rawMessage: String {
        switch self {
        case let .alreadyInstalled(name, source): "已经装了一个叫「\(name)」的插件(来自 \(source))。先删掉它,再装这个。"
        case let .invalidName(name): PluginManifestError.invalidName(name).message
        case let .notInstalled(name): "没有装叫「\(name)」的插件。"
        case let .unreadable(name, reason): "插件「\(name)」的 state.json 读不出:\(reason)"
        case let .unwritable(name, reason): "插件「\(name)」的 state.json 写不了:\(reason)"
        }
    }
}

/// 插件目录与各自的 state.json。一个插件一个子目录,没有总清单文件(设计 b.1)
public actor PluginStore {
    private let root: URL

    /// `root` 是 ~/.vela/plugins;测试给临时目录
    public init(root: URL) {
        self.root = root
    }

    public func installed() -> [InstalledPlugin] {
        tighten(root, to: 0o700)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        return names.sorted().filter { !$0.hasPrefix(".") && isDirectory(folder($0)) }.map { name in
            tighten(folder(name), to: 0o700)
            tighten(folder(name).appendingPathComponent("state.json"), to: 0o600)
            return plugin(name)
        }
    }

    /// 记下一个新插件;同名的已经在就不动它
    public func add(_ name: String, record: PluginRecord) throws {
        guard PluginName.isValid(name) else { throw PluginStoreError.invalidName(name) }
        if FileManager.default.fileExists(atPath: folder(name).path) {
            let source = (try? load(name))?.source.label ?? folder(name).path
            throw PluginStoreError.alreadyInstalled(name: name, source: source)
        }
        try makeDirectory(root)
        tighten(root, to: 0o700)
        // 先在临时目录里备齐再改名:半路断了不会占住这个名字
        let staging = root.appendingPathComponent(".staging-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: staging) } // 改名成功后它已经不在了
        try makeDirectory(staging)
        try makeDirectory(staging.appendingPathComponent("data"))
        try save(record, name: name, in: staging)
        try FileManager.default.moveItem(at: staging, to: folder(name))
    }

    public func setEnabled(_ enabled: Bool, for name: String) throws {
        try save(load(name).with(enabled: enabled), name: name, in: folder(name))
    }

    public func setValues(_ values: [String: PluginValue], for name: String) throws {
        try save(load(name).with(values: values), name: name, in: folder(name))
    }

    private func plugin(_ name: String) -> InstalledPlugin {
        var record: PluginRecord?
        var manifest: PluginManifest?
        var problem: String?
        var code = folder(name).appendingPathComponent("code")
        do {
            guard PluginName.isValid(name) else { throw PluginStoreError.invalidName(name) }
            let loaded = try load(name)
            record = loaded
            if case let .folder(path) = loaded.source {
                code = URL(fileURLWithPath: path)
                (manifest, problem) = folderManifest(code, name: name)
            } else {
                problem = "这个插件是从 GitHub 装的,这一版还读不了。"
            }
        } catch let PluginStoreError.unreadable(_, reason) {
            problem = "state.json 读不出:\(reason)"
        } catch let error as PluginStoreError {
            problem = error.message
        } catch {
            problem = "state.json 读不出:\(error.localizedDescription)"
        }
        return InstalledPlugin(name: name, record: record, manifest: manifest, codeDirectory: code,
                               dataDirectory: folder(name).appendingPathComponent("data"), problem: problem.map(PluginText.line))
    }

    /// 本机文件夹的插件每次现读
    private func folderManifest(_ code: URL, name: String) -> (PluginManifest?, String?) {
        guard isDirectory(code) else { return (nil, "找不到文件夹 \(code.path)") }
        switch PluginDirectory(root: code).manifest(folderName: code.lastPathComponent) {
        case let .failure(error):
            return (nil, error.message)
        case let .success(manifest) where manifest.name != name:
            return (nil, "state.json 所在的目录叫「\(name)」,清单里的名字是「\(manifest.name)」,两个要一样。")
        case let .success(manifest):
            return (manifest, nil)
        }
    }

    private func folder(_ name: String) -> URL {
        root.appendingPathComponent(name, isDirectory: true)
    }

    private func isDirectory(_ url: URL) -> Bool {
        var directory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &directory) && directory.boolValue
    }

    private func makeDirectory(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    /// 手写的目录与 state.json 多半是 0755/0644。链接不动;改不了(不是自己的文件)就照原样读
    private func tighten(_ url: URL, to mode: Int) {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        guard let type = attributes?[.type] as? FileAttributeType, type != .typeSymbolicLink else { return }
        try? FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
    }

    private func load(_ name: String) throws -> PluginRecord {
        guard PluginName.isValid(name), isDirectory(folder(name)) else { throw PluginStoreError.notInstalled(name) }
        guard let data = PluginDirectory(root: folder(name)).read("state.json") else {
            throw PluginStoreError.unreadable(name: name, reason: "没有这个文件,或超过 1 MiB")
        }
        do {
            return try PluginRecord.decode(data)
        } catch {
            throw PluginStoreError.unreadable(name: name, reason: error.reason)
        }
    }

    private func save(_ record: PluginRecord, name: String, in directory: URL) throws {
        let data: Data
        do {
            data = try record.encoded()
        } catch let error as PluginRecordError {
            throw PluginStoreError.unwritable(name: name, reason: error.reason)
        }
        // 写得进却读不回来的不写
        guard data.count <= PluginDirectory.fileLimit else {
            throw PluginStoreError.unwritable(name: name, reason: "超过 1 MiB")
        }
        let url = directory.appendingPathComponent("state.json")
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}
