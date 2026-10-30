import Foundation
import Session

/// Vela 的数据根目录 `~/.vela`(ADR-0020):会话记录、用量统计、识别语料、事件日志都在这里。
enum VelaHome {
    static let root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".vela", isDirectory: true)

    static func url(_ path: String) -> URL {
        root.appendingPathComponent(path, isDirectory: false)
    }

    /// 启动时最先调用:建 0700 的数据根目录,并把旧目录(~/Library/Application Support/Vela)的数据搬进来。
    static func prepare() {
        guard let legacy = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Vela", isDirectory: true) else { return }
        DataHomeMigration.run(from: legacy, to: root)
    }
}
