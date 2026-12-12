import Foundation
@testable import Memory

/// 每个测试一个临时记忆目录;编号按给定的串依次发
func makeStore(suffixes: [String] = []) -> MemoryStore {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("memory-tests-\(UUID().uuidString)")
    let counter = SuffixCounter(suffixes)
    return MemoryStore(directory: directory, makeSuffix: { counter.next() })
}

final class SuffixCounter: @unchecked Sendable {
    private var queue: [String]
    private let lock = NSLock()
    init(_ queue: [String]) { self.queue = queue }
    func next() -> String {
        lock.lock()
        defer { lock.unlock() }
        return queue.isEmpty ? MemoryStore.randomSuffix() : queue.removeFirst()
    }
}

/// 2026-12-12 14:03:10 本地时间往后 `offset` 秒
func at(_ offset: TimeInterval = 0, day: Int = 12) -> Date {
    var parts = DateComponents()
    (parts.year, parts.month, parts.day, parts.hour, parts.minute, parts.second) = (2026, 12, day, 14, 3, 10)
    return Calendar.current.date(from: parts)!.addingTimeInterval(offset)
}

func sampleArchive(_ taskID: String = "t-8f3a00000000", instruction: String = "扫下载文件夹,列出上个月的安装包和大小;只列不删",
                   day: Int = 12) -> TaskArchive {
    TaskArchive(
        taskID: taskID, kind: "files", instruction: instruction, outcome: .completed, conclusion: "7 个安装包,共 2.1 GB",
        dispatchedAt: at(day: day), startedAt: at(1, day: day), endedAt: at(100, day: day),
        steps: [.init(tool: "run_script", note: "列出了 7 个文件"), .init(tool: "look", note: "看了一眼")],
        journalID: "20261212-140310-a1b2c3", noticesRead: 1, noticesUnread: 0)
}

let sampleCheckpoint = """
〔此前对话的检查点(系统整理)〕
## 1. 用户的请求与意图
整理下载文件夹
## 6. 当前工作
正在清理安装包。还剩两个
## 7. 下一步
无
"""
