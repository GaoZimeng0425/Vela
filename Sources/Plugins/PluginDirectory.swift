import Foundation

/// 读一个插件目录:路径(连同链接指过去的地方)不许出目录,单个文件有大小上限(设计 e.1)
public struct PluginDirectory: Sendable {
    public static let fileLimit = 1 << 20

    private let root: URL

    public init(root: URL) {
        self.root = root.resolvingSymlinksInPath()
    }

    public func manifest(folderName: String) -> Result<PluginManifest, PluginManifestError> {
        PluginManifest.parse(folderName: folderName, read: read, list: list)
    }

    func read(_ path: String) -> Data? {
        guard let url = resolved(path),
              let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true, (values.fileSize ?? .max) <= Self.fileLimit
        else { return nil }
        return try? Data(contentsOf: url)
    }

    func list(_ path: String) -> [String]? {
        guard let url = resolved(path), let names = try? FileManager.default.contentsOfDirectory(atPath: url.path) else {
            return nil
        }
        return names.sorted()
    }

    private func resolved(_ path: String) -> URL? {
        let url = (path.isEmpty ? root : root.appendingPathComponent(path)).resolvingSymlinksInPath()
        let base = root.pathComponents
        return url.pathComponents.starts(with: base) && !url.pathComponents.dropFirst(base.count).contains("..") ? url : nil
    }
}
