import Foundation
import Session

/// 定时的小状态文件(`~/.vela/schedule-state.json`,与 triggers.json 同目录,随其余数据一起迁移):
/// 每个定时项「第一次见到」的时刻(这之前的点不补)与最近一次发出(或因错过太久作罢)的点。
/// 时间表改了(指纹变了)当新的一项重记「第一次见到」。配置里去掉的项一并删掉,再加回来也从那时起算。
/// 文件读不出当没有记录:所有项从现在起算、不补以前的点(宁可少补,不乱补)。
final class ScheduleState {
    struct Entry: Codable, Equatable {
        var spec: String
        var firstSeen: Date
        var lastFired: Date?
    }

    private let url: URL?
    private(set) var entries: [String: Entry]

    /// url 为 nil:只在内存里(测试)
    init(url: URL?) {
        self.url = url
        entries = url.flatMap { try? Data(contentsOf: $0) }.flatMap { try? Self.decoder.decode([String: Entry].self, from: $0) } ?? [:]
    }

    /// 按当前配置对一遍:新的、时间表改了的记「第一次见到 = now」,去掉的删掉
    func sync(_ schedules: [ScheduleTrigger], now: Date) {
        var next: [String: Entry] = [:]
        for item in schedules {
            let fingerprint = item.spec.fingerprint
            if let old = entries[item.name], old.spec == fingerprint {
                next[item.name] = old
            } else {
                next[item.name] = Entry(spec: fingerprint, firstSeen: now, lastFired: nil)
            }
        }
        guard next != entries else { return }
        entries = next
        save()
    }

    /// 这一项不晚于这个时刻的点都已处理过(第一次见到之前的,或已发出 / 作罢的)
    func handledThrough(_ name: String) -> Date? {
        guard let entry = entries[name] else { return nil }
        return max(entry.firstSeen, entry.lastFired ?? entry.firstSeen)
    }

    func markHandled(_ name: String, slot: Date) {
        guard var entry = entries[name] else { return }
        entry.lastFired = max(entry.lastFired ?? slot, slot)
        entries[name] = entry
        save()
    }

    private func save() {
        guard let url else { return }
        do {
            let data = try Self.encoder.encode(entries)
            try data.write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch {
            DebugLog.write("定时状态写不进 \(url.lastPathComponent):\(error)")
        }
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        return encoder
    }()

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return decoder
    }()
}
