import Foundation

/// 事件日志一行:事件 + 分发去向(ADR-0015.3 JSONL 可回放)。
/// 无人认领的事件 routedTo 为空——「错过了什么」躺在文件里可查。
public struct EventLogLine: Sendable, Equatable, Codable {
    public let event: VelaEvent
    public let routedTo: [String]
    public let recordedAt: TimeInterval

    public init(event: VelaEvent, routedTo: [String], recordedAt: TimeInterval = Date().timeIntervalSince1970) {
        self.event = event
        self.routedTo = routedTo
        self.recordedAt = recordedAt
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

    /// 追加一行(单次 write;并发由锁串行化)。
    public func append(_ line: EventLogLine) {
        guard var data = try? JSONEncoder().encode(line) else { return }  // 编码失败:静默丢弃
        data.append(0x0A)
        lock.withLock {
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
            guard let handle = try? FileHandle(forWritingTo: url) else { return }
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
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
