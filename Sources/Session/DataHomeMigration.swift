import Foundation

/// 旧数据目录(~/Library/Application Support/Vela)→ 数据根目录(~/.vela)的一次性搬迁(ADR-0020)。
/// 每项单独兜底,一项失败不影响其余;目标已存在时合并而不是跳过——旧数据不丢。失败只打调试日志,不阻塞启动。
public enum DataHomeMigration {
    /// 已退役的旧文件(会话延续改读会话记录)
    static let retired = ["last-session.json"]

    public static func run(from legacy: URL, to root: URL) {
        let fm = FileManager.default
        attempt("建数据根目录") { try Self.makePrivateDirectory(root) }
        guard fm.fileExists(atPath: legacy.path) else { return }
        attempt("用量统计") { try mergeUsage(legacy.appendingPathComponent("usage-stats.json"), into: root.appendingPathComponent("usage-stats.json")) }
        attempt("识别语料") { try mergeDirectory(legacy.appendingPathComponent("asr-corpus"), into: root.appendingPathComponent("asr-corpus")) }
        attempt("事件日志") { try prependLines(legacy.appendingPathComponent("events.jsonl"), into: root.appendingPathComponent("events.jsonl")) }
        for name in retired where fm.fileExists(atPath: legacy.appendingPathComponent(name).path) {
            attempt("删除 \(name)") { try fm.removeItem(at: legacy.appendingPathComponent(name)) }
        }
        attempt("删除旧目录") {
            if try fm.contentsOfDirectory(atPath: legacy.path).allSatisfy({ $0 == ".DS_Store" }) {
                try fm.removeItem(at: legacy)
            }
        }
    }

    /// 记录含原话、屏幕内容与截图:目录 0700(已存在的也收紧),本机其他账户不可读
    private static func makePrivateDirectory(_ url: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    }

    private static func attempt(_ step: String, _ body: () throws -> Void) {
        do {
            try body()
        } catch {
            DebugLog.write("迁移到 ~/.vela:\(step)失败: \(error.localizedDescription)")
        }
    }

    /// 目标不存在直接搬;都在就按天相加(会话数、字数)。旧文件读不出时改名 `.legacy` 搬过去留底。
    static func mergeUsage(_ source: URL, into target: URL) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: source.path) else { return }
        guard fm.fileExists(atPath: target.path) else { return try fm.moveItem(at: source, to: target) }
        guard let old = days(source), let current = days(target) else {
            let aside = target.deletingLastPathComponent().appendingPathComponent("usage-stats.legacy.json")
            if !fm.fileExists(atPath: aside.path) { try fm.moveItem(at: source, to: aside) }
            return
        }
        let merged = current.merging(old) { new, legacy in
            ["sessions": (new["sessions"] ?? 0) + (legacy["sessions"] ?? 0),
             "characters": (new["characters"] ?? 0) + (legacy["characters"] ?? 0)]
        }
        try JSONSerialization.data(withJSONObject: ["days": merged], options: [.sortedKeys]).write(to: target, options: .atomic)
        try fm.removeItem(at: source)
    }

    private static func days(_ url: URL) -> [String: [String: Int]]? {
        guard let data = try? Data(contentsOf: url),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return object["days"] as? [String: [String: Int]]  // 结构不对 = 读不出,走改名留底,不当空数据合并
    }

    /// 目录:目标不存在整体搬;否则逐个文件搬,同名的保留目标那份(旧的留在原处)。
    static func mergeDirectory(_ source: URL, into target: URL) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: source.path) else { return }
        guard fm.fileExists(atPath: target.path) else { return try fm.moveItem(at: source, to: target) }
        for name in try fm.contentsOfDirectory(atPath: source.path) {
            let to = target.appendingPathComponent(name)
            if !fm.fileExists(atPath: to.path) { try fm.moveItem(at: source.appendingPathComponent(name), to: to) }
        }
        if try fm.contentsOfDirectory(atPath: source.path).allSatisfy({ $0 == ".DS_Store" }) {
            try fm.removeItem(at: source)
        }
    }

    /// 只追加的日志:目标不存在直接搬;否则旧内容接在前面(旧的更早)。
    static func prependLines(_ source: URL, into target: URL) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: source.path) else { return }
        guard fm.fileExists(atPath: target.path) else { return try fm.moveItem(at: source, to: target) }
        var combined = try Data(contentsOf: source)
        if combined.last.map({ $0 != 0x0A }) ?? false { combined.append(0x0A) }
        combined.append(try Data(contentsOf: target))
        try combined.write(to: target, options: .atomic)
        try fm.removeItem(at: source)
    }
}
