import Foundation

/// 离线假客户端:按剧本逐轮回放 StreamEvent,用于无 key 冒烟与单测。
public final class MockClient: LLMClient, @unchecked Sendable {
    public let name = "mock"
    private let script: [[StreamEvent]]
    private var callIndex = 0
    private let lock = NSLock()

    public init(script: [[StreamEvent]]) {
        self.script = script
    }

    /// 默认剧本:调 now 工具 → 调 read_file 工具 → 汇总回答
    public convenience init() {
        self.init(script: [
            [
                .textDelta("我先看看现在几点。\n"),
                .toolCallStart(id: "toolu_1", name: "now"),
                .toolCallDelta(id: "toolu_1", jsonFragment: "{\"format\":"),
                .toolCallDelta(id: "toolu_1", jsonFragment: "\"iso\"}"),
                .messageDone(stopReason: .toolUse, usage: TokenUsage(inputTokens: 100, outputTokens: 20)),
            ],
            [
                .toolCallStart(id: "toolu_2", name: "read_file"),
                .toolCallDelta(id: "toolu_2", jsonFragment: "{\"path\":"),
                .toolCallDelta(id: "toolu_2", jsonFragment: "\"AGENTS.md\"}"),
                .messageDone(stopReason: .toolUse, usage: TokenUsage(inputTokens: 180, outputTokens: 15)),
            ],
            [
                .textDelta("现在是 "),
                .textDelta("2026 年某个时刻;AGENTS.md 的开头我也读到了。"),
                .messageDone(stopReason: .endTurn, usage: TokenUsage(inputTokens: 260, outputTokens: 30)),
            ],
        ])
    }

    public var callsMade: Int {
        lock.lock(); defer { lock.unlock() }
        return callIndex
    }

    public func stream(_ request: LLMRequest) -> AsyncThrowingStream<StreamEvent, Error> {
        lock.lock()
        let events = script[min(callIndex, max(script.count - 1, 0))]
        callIndex += 1
        lock.unlock()

        return AsyncThrowingStream { continuation in
            let task = Task {
                for event in events {
                    if Task.isCancelled { break }
                    continuation.yield(event)
                    try? await Task.sleep(nanoseconds: 8_000_000)
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
