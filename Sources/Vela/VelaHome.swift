import Foundation
import Session

/// Vela 的数据根目录 `~/.vela`(ADR-0020):会话记录、用量统计、识别语料、事件日志都在这里。
enum VelaHome {
    static let root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".vela", isDirectory: true)

    static func url(_ path: String) -> URL {
        root.appendingPathComponent(path, isDirectory: false)
    }

    /// 旧数据目录(ADR-0020 之前):~/Library/Application Support/Vela/
    static var legacy: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Vela", isDirectory: true)
    }

    /// 迁进 `~/.vela` 的旧数据(目标已存在则不动)
    static let migrated = ["usage-stats.json", "asr-corpus", "events.jsonl"]
    /// 已退役的旧文件(会话延续改读会话记录)
    static let retired = ["last-session.json"]

    /// 启动时一次性搬迁:搬 `migrated`、删 `retired`,旧目录搬空后删除。失败只打调试日志,不阻塞启动。
    static func migrateLegacy(from legacy: URL? = legacy, to root: URL = root) {
        let fm = FileManager.default
        guard let legacy, fm.fileExists(atPath: legacy.path) else { return }
        do {
            try fm.createDirectory(at: root, withIntermediateDirectories: true)
            for name in migrated {
                let source = legacy.appendingPathComponent(name)
                let target = root.appendingPathComponent(name)
                guard fm.fileExists(atPath: source.path), !fm.fileExists(atPath: target.path) else { continue }
                try fm.moveItem(at: source, to: target)
            }
            for name in retired where fm.fileExists(atPath: legacy.appendingPathComponent(name).path) {
                try fm.removeItem(at: legacy.appendingPathComponent(name))
            }
            if try fm.contentsOfDirectory(atPath: legacy.path).filter({ $0 != ".DS_Store" }).isEmpty {
                try fm.removeItem(at: legacy)
            }
        } catch {
            AgentFlow.dbg("旧数据迁移到 ~/.vela 失败: \(error.localizedDescription)")
        }
    }
}
