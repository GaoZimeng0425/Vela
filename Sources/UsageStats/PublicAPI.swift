import Foundation

/// UsageStats — 用量统计(听写次数/字数,今日与累计)。
/// 存储:JSON,默认 `~/Library/Application Support/VoiceOS/usage-stats.json`。
public struct DayStats: Codable, Equatable, Sendable {
    public var sessions: Int
    public var characters: Int

    public init(sessions: Int = 0, characters: Int = 0) {
        self.sessions = sessions
        self.characters = characters
    }

    static func + (lhs: DayStats, rhs: DayStats) -> DayStats {
        DayStats(sessions: lhs.sessions + rhs.sessions,
                 characters: lhs.characters + rhs.characters)
    }
}

public protocol UsageStatsRecording: Sendable {
    /// 记录一次完成的听写(终稿文本)
    func record(dictationFinal text: String) async
    func today() async -> DayStats
    func total() async -> DayStats
}

public extension UsageStatsRecording {
    /// 估算节省时间(分钟):按 说 250 字/分钟 vs 打字 60 字/分钟 的差值。
    /// 粗算但量级正确,展示用。
    func estimatedMinutesSaved(_ stats: DayStats) -> Int {
        Double(stats.characters) * (1.0 / 60.0 - 1.0 / 250.0) > 0
            ? Int((Double(stats.characters) * (1.0 / 60.0 - 1.0 / 250.0)).rounded())
            : 0
    }
}

/// JSON 文件实现。actor 串行化读写;每次 record 后即写盘(量小,不值得节流)。
public actor JSONUsageStatsStore: UsageStatsRecording {
    private struct FileShape: Codable {
        var days: [String: DayStats] = [:]
    }

    private var days: [String: DayStats]
    private let url: URL
    private let now: @Sendable () -> Date
    private let calendar: @Sendable (Date) -> String

    public init(
        fileURL: URL? = nil,
        now: @escaping @Sendable () -> Date = Date.init,
        dayKey: @escaping @Sendable (Date) -> String = { JSONUsageStatsStore.defaultDayKey($0) }
    ) {
        self.url = fileURL ?? Self.defaultURL()
        self.now = now
        self.calendar = dayKey
        if let data = try? Data(contentsOf: url),
           let decoded = try? JSONDecoder().decode(FileShape.self, from: data) {
            days = decoded.days
        } else {
            days = [:]
        }
    }

    public func record(dictationFinal text: String) {
        let key = calendar(now())
        days[key, default: DayStats()] = (days[key] ?? DayStats())
            + DayStats(sessions: 1, characters: text.count)
        persist()
    }

    public func today() -> DayStats {
        days[calendar(now())] ?? DayStats()
    }

    public func total() -> DayStats {
        days.values.reduce(DayStats(), +)
    }

    // MARK: - 私有

    private func persist() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(FileShape(days: days)) else { return }
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }

    static func defaultURL() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("VoiceOS/usage-stats.json")
    }

    /// 本地时区 yyyy-MM-dd
    public static func defaultDayKey(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }
}
