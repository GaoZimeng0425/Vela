import EventCore
import Foundation

/// routes.json 的写入口(ADR-0064):写之前原样留一份备份,原子写;是链接的写到指向的那个文件
enum RouteFile {
    /// 平时改写用的备份名;初始化迁移用另一个,不被后来的改写盖掉
    static let backupName = "routes.json.bak"
    static let seedBackupName = "routes.json.before-seed"

    static func encode(_ table: RouteTable) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(table)
    }

    static func write(_ table: RouteTable, to url: URL, backup: String = backupName) throws {
        let target = url.resolvingSymlinksInPath()
        if let original = try? Data(contentsOf: target) {
            try RegularFile.write(original, to: url.deletingLastPathComponent().appendingPathComponent(backup))
        }
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try RegularFile.write(encode(table), to: target)
    }
}
