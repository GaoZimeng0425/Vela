import Foundation
import Testing
import AgentCore
@testable import Session

/// 上次会话落盘(ADR-0014):原子写、读回、损坏/缺失静默。
@Suite("LastSessionStore")
struct LastSessionStoreTests {
    private func makeTempStore() -> LastSessionStore {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vela-last-session-\(UUID().uuidString)")
        return LastSessionStore(url: dir.appendingPathComponent("last-session.json"))
    }

    private func sampleRecord() -> LastSessionRecord {
        let call = ToolCall(id: "c1", name: "open_app", args: ["name": "备忘录"])
        let log = Conversation(items: [
            .user("用户说:「打开备忘录」"),
            .observation(Observation(text: "屏幕", imageJPEG: Data([1, 2, 3]))),  // 剥离发生在编排层,store 原样存
            .assistant(AssistantMessage(text: "", calls: [call])),
            .toolResult(callID: "c1", name: "open_app", result: .success("已打开")),
            .assistant(AssistantMessage(text: "好了")),
        ])
        return LastSessionRecord(conversation: log, endedAt: 1_800_000_000, grantedRuleIDs: ["terminal-enter"])
    }

    @Test("写后读回:字段完整一致")
    func roundTrip() throws {
        let store = makeTempStore()
        let record = sampleRecord()
        store.write(record)
        let loaded = try #require(store.load())
        #expect(loaded == record)
    }

    @Test("缺失:返回 nil 不抛")
    func missingFile() {
        #expect(makeTempStore().load() == nil)
    }

    @Test("损坏:静默 nil,不抛")
    func corruptedFile() throws {
        let store = makeTempStore()
        store.write(sampleRecord())  // 先建目录
        try Data("not json".utf8).write(to: store.url, options: .atomic)
        #expect(store.load() == nil)
    }

    @Test("写入目录不存在:自动建目录不抛")
    func createsDirectory() {
        let store = makeTempStore()
        store.write(sampleRecord())
        #expect(FileManager.default.fileExists(atPath: store.url.path))
    }
}
