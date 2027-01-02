import Foundation

/// 模拟桌面的文件夹在磁盘上的样子:临时目录当主目录,「桌面」「文稿」「下载」放到 Desktop、Documents、Downloads。
/// 用完随对象一起删
final class SimFiles: Sendable {
    private static let roots = ["桌面": "Desktop", "文稿": "Documents", "下载": "Downloads"]
    /// 按月份整理时看的日期;没列的算 2027-01-05
    private static let dates = ["截图-0102.png": "2027-01-02", "截图-0115.png": "2027-01-15", "发票-十一月.pdf": "2026-11-10",
                                "照片-001.jpg": "2026-12-20", "照片-002.png": "2026-12-21", "截图-0201.png": "2027-02-01"]

    let home: URL

    init() throws {
        home = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("vela-bench-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: home) }

    func write(_ folders: [String: [String]]) throws {
        for root in Self.roots.values { try? FileManager.default.removeItem(at: home.appendingPathComponent(root)) }
        for (name, directory) in Self.roots {
            try fill(home.appendingPathComponent(directory), with: name, of: folders)
        }
    }

    private func fill(_ directory: URL, with name: String, of folders: [String: [String]]) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for item in folders[name] ?? [] {
            let url = directory.appendingPathComponent(item)
            if folders[item] != nil {
                try fill(url, with: item, of: folders)
            } else {
                try Data("模拟文件 \(item)".utf8).write(to: url)
                let day = try Date("\(Self.dates[item] ?? "2027-01-05")T12:00:00Z", strategy: .iso8601)
                try FileManager.default.setAttributes([.creationDate: day, .modificationDate: day], ofItemAtPath: url.path)
            }
        }
    }

    /// 文件夹 → 里面的条目,隐藏文件不算。不同地方的同名文件夹并成一个
    func read() -> [String: [String]] {
        let labels = Dictionary(uniqueKeysWithValues: Self.roots.map { ($1, $0) })
        var folders: [String: [String]] = [:]
        var waiting = contents(of: home).filter(\.hasDirectoryPath).map { (labels[$0.lastPathComponent] ?? $0.lastPathComponent, $0) }
        while let (name, directory) = waiting.popLast() {
            let items = contents(of: directory)
            folders[name, default: []] += items.map(\.lastPathComponent)
            waiting += items.filter(\.hasDirectoryPath).map { ($0.lastPathComponent, $0) }
        }
        return folders
    }

    private func contents(of directory: URL) -> [URL] {
        let found = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isDirectoryKey],
                                                                 options: .skipsHiddenFiles)
        return (found ?? []).sorted { $0.lastPathComponent < $1.lastPathComponent }
    }
}
