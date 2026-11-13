import Foundation

/// 事件日志一行:盖过章的事件 + 分发去向(ADR-0015.3 JSONL 可回放)。
/// 日志也是去重与序号的来源:hub 启动时据此恢复。
/// 无人认领或超过事件链深度的事件 routedTo 为空——「错过了什么」躺在文件里可查。
public struct EventLogLine: Sendable, Equatable, Codable {
    public let event: SubscriberEvent
    public let routedTo: [String]

    public init(event: SubscriberEvent, routedTo: [String]) {
        self.event = event
        self.routedTo = routedTo
    }
}

/// JSONL 追加写 + 全量读回;轮转(超阈值改名 .1,覆盖旧档);坏行跳过;写失败静默。
/// 落盘是尽力而为的便利,不该影响事件管道本身。
public final class EventLog: Sendable, @unchecked Sendable {
    public static let defaultRotateBytes = 10 * 1024 * 1024

    public let url: URL
    private let rotateBytes: Int
    private let lock = NSLock()

    public init(url: URL, rotateBytes: Int = EventLog.defaultRotateBytes) {
        self.url = url
        self.rotateBytes = max(1, rotateBytes)
    }

    /// 追加一行(单次 write;并发由锁串行化)。返回是否落盘——日志是去重与序号的依据,
    /// 没落盘的事件 hub 不派发(否则重启后会被当新事件再处理一次)。
    /// 编码失败(如 body 里有 NaN/无穷大)或写盘失败返回 false。
    @discardableResult
    public func append(_ line: EventLogLine) -> Bool {
        guard var data = try? JSONEncoder().encode(line) else { return false }
        data.append(0x0A)
        return lock.withLock {
            let fm = FileManager.default
            try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let size = (try? fm.attributesOfItem(atPath: url.path))?[.size] as? Int ?? 0
            if size >= rotateBytes {
                let archived = url.appendingPathExtension("1")
                try? fm.removeItem(at: archived)
                try? fm.moveItem(at: url, to: archived)
            }
            if !fm.fileExists(atPath: url.path) {
                fm.createFile(atPath: url.path, contents: nil)
            }
            guard let handle = try? FileHandle(forUpdating: url) else { return false }
            defer { try? handle.close() }
            guard let end = try? handle.seekToEnd() else { return false }
            // 上次崩溃可能留下没换行的半行:先补换行,免得新行粘上去一起读不出
            var payload = data
            if end > 0 {
                try? handle.seek(toOffset: end - 1)
                if (try? handle.read(upToCount: 1)) != Data([0x0A]) { payload.insert(0x0A, at: 0) }
                _ = try? handle.seekToEnd()
            }
            return (try? handle.write(contentsOf: payload)) != nil
        }
    }

    /// 全量读回(轮转档在前,时序靠前的先出);坏行跳过,不抛。
    public func readAll() -> [EventLogLine] {
        let decoder = JSONDecoder()
        var lines: [EventLogLine] = []
        for url in [url.appendingPathExtension("1"), url] {
            guard let data = try? Data(contentsOf: url) else { continue }
            for chunk in data.split(separator: 0x0A) {
                if let line = try? decoder.decode(EventLogLine.self, from: chunk) {
                    lines.append(line)
                }
            }
        }
        return lines
    }
}
