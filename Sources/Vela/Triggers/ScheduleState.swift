import Foundation
import Session

/// 一项处理到哪了
struct ScheduleHistory: Sendable, Equatable {
    /// 最近一次处理掉的点(发出的,或错过太久作罢的)
    var lastFired: Date?
    /// 最近一次真的发出去的点
    var lastRang: Date?
}

/// 定时的小状态文件(`~/.vela/schedule-state.json`,与 triggers.json 同目录,随其余数据一起迁移):
/// 每个定时项「第一次见到」的时刻(这之前的点不补)与最近一次发出(或因错过太久作罢)的点。
/// 时间表改了(指纹变了)当新的一项重记「第一次见到」。配置里去掉的项一并删掉,再加回来也从那时起算。
/// 文件读不出当没有记录:所有项从现在起算、不补以前的点(宁可少补,不乱补)。
/// 读走 open + fstat(普通文件、不超过 1 MiB),写走同目录临时文件(创建即 600)再改名(RegularFile)。
final class ScheduleState {
    struct Entry: Codable, Equatable {
        var spec: String
        var firstSeen: Date
        var lastFired: Date?
        /// 最近一次真的发出去的点(lastFired 还包括错过太久作罢的)
        var lastRang: Date?
    }

    private let url: URL?
    private(set) var entries: [String: Entry]

    static let maxBytes = 1024 * 1024

    /// url 为 nil:只在内存里(测试)。打开时顺手清掉上次写到一半留下的临时文件
    init(url: URL?) {
        self.url = url
        if let url { RegularFile.removeLeftovers(of: url) }
        entries = url.map(Self.load) ?? [:]
    }

    private static func load(_ url: URL) -> [String: Entry] {
        switch RegularFile.read(url, maxBytes: maxBytes) {
        case nil: return [:]
        case .failure(let failure)?:
            DebugLog.write("定时状态 \(url.lastPathComponent) 读不出(\(failure)),各项从现在重新起算")
            return [:]
        case .success(let data)?:
            guard let entries = try? decoder.decode([String: Entry].self, from: data) else {
                DebugLog.write("定时状态 \(url.lastPathComponent) 解不开,各项从现在重新起算")
                return [:]
            }
            return entries
        }
    }

    /// 按当前配置对一遍:新的、时间表改了的记「第一次见到 = now」,去掉的删掉。暂停的也删(继续时从那一刻起算,
    /// 不补暂停期间的点);处理过的一次性项例外,留着记录,免得再响一次
    /// `keepingUnlisted`:清单还不算数(配置没读进来),不在清单里的记录留着
    func sync(_ schedules: [ScheduleTrigger], now: Date, keepingUnlisted: Bool = false) {
        var next: [String: Entry] = keepingUnlisted ? entries : [:]
        for item in schedules {
            let fingerprint = item.spec.fingerprint
            let old = entries[item.name].flatMap { $0.spec == fingerprint ? $0 : nil }
            if item.paused {
                if let old, old.lastFired != nil, item.spec.isOnce { next[item.name] = old }
                continue
            }
            next[item.name] = old ?? Entry(spec: fingerprint, firstSeen: now, lastFired: nil)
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

    /// 「已处理到」比 now 晚出 tolerance 以上(系统时间被往回拨过):当刚第一次见到,重新起算;返回是否重置了
    func forgetIfAhead(_ name: String, now: Date, by tolerance: TimeInterval) -> Bool {
        guard let entry = entries[name], let handled = handledThrough(name), handled > now.addingTimeInterval(tolerance) else {
            return false
        }
        entries[name] = Entry(spec: entry.spec, firstSeen: now, lastFired: nil)
        save()
        return true
    }

    var history: [String: ScheduleHistory] {
        entries.mapValues { ScheduleHistory(lastFired: $0.lastFired, lastRang: $0.lastRang) }
    }

    /// `rang`:这个点发出去了(false = 错过太久作罢)
    func markHandled(_ name: String, slot: Date, rang: Bool = true) {
        guard var entry = entries[name] else { return }
        entry.lastFired = max(entry.lastFired ?? slot, slot)
        if rang { entry.lastRang = max(entry.lastRang ?? slot, slot) }
        entries[name] = entry
        save()
    }

    private func save() {
        guard let url else { return }
        do {
            try RegularFile.write(Self.encoder.encode(entries), to: url)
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
